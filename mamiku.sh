#!/usr/bin/env bash
# mamiku — BNT (Blocknet) CPU miner, manual run, zero dev fee.
#
# Fitur:
#   - auto deteksi sistem (vCPU, RAM, hugepages, AVX-512) dan pilih thread optimal
#   - auto deploy wallet + worker name acak (mamiyou-<acak>)
#   - auto restart miner kalau mati (supervisor loop, exponential backoff)
#   - binary seine v0.3.1 yang sudah dipatch DEV_FEE_PERCENT = 0.0
#
# Pemakaian:
#   ./mamiku.sh                  # jalan di foreground, auto restart
#   ./mamiku.sh --detect         # cuma tampilkan hasil deteksi, tidak mining
#   ./mamiku.sh --threads 32     # override jumlah thread
#   ./mamiku.sh --worker tetap1  # override worker name (default acak)
#   ./mamiku.sh --install        # pasang sebagai systemd service (butuh root)
#   ./mamiku.sh --once           # jalankan sekali, tanpa auto restart
#
set -uo pipefail

# ---------------------------------------------------------------- konfigurasi
WALLET_DEFAULT="PLMGsifmTC9Zn5pHqcMkbayvzSG3SBX6vAwJts3KQCwfGRsznpv2qdyCFyRpnh46TwcQu8mLEu1CVdHdQzsx7Ty637GQc"
POOL_DEFAULT="bntpool.com:3333"
WORKER_PREFIX="mamiyou"
PROFILE_DEFAULT="throughput"

# ukuran kerja seine: satu thread CPU butuh ~2 GiB RAM
RAM_PER_THREAD_GB=2

# sisa core yang disisakan supaya mesin tetap responsif
RESERVED_CORES=2

# batas atas thread (di atas ini tambahan thread tidak menambah hashrate,
# karena Argon2id itu memory-bandwidth bound)
THREADS_CEILING=128

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="${SCRIPT_DIR}/bin"
BIN="${BIN_DIR}/seine"
LOG_DIR="${SCRIPT_DIR}/logs"
LOG="${LOG_DIR}/miner.log"
STATE_FILE="${SCRIPT_DIR}/.mamiku.state"

WALLET="$WALLET_DEFAULT"
POOL="$POOL_DEFAULT"
THREADS=""
WORKER=""
PROFILE="$PROFILE_DEFAULT"
MODE="run"          # run | detect | install | once
DAEMON=0

# --------------------------------------------------------------------- utils
c_reset=""; c_dim=""; c_grn=""; c_ylw=""; c_red=""; c_cyn=""
if [ -t 1 ]; then
    c_reset=$'\033[0m'; c_dim=$'\033[2m'; c_grn=$'\033[32m'
    c_ylw=$'\033[33m'; c_red=$'\033[31m'; c_cyn=$'\033[36m'
fi

log()  { printf '%s[%s]%s %s\n' "$c_dim" "$(date '+%F %T')" "$c_reset" "$*"; }
ok()   { printf '%s✔%s %s\n' "$c_grn" "$c_reset" "$*"; }
warn() { printf '%s!%s %s\n' "$c_ylw" "$c_reset" "$*"; }
die()  { printf '%s✘%s %s\n' "$c_red" "$c_reset" "$*" >&2; exit 1; }

need() {
    command -v "$1" >/dev/null 2>&1 || die "perintah '$1' tidak ada. install dulu."
}

usage() {
    sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
}

# ----------------------------------------------------------------- argumen
while [ $# -gt 0 ]; do
    case "$1" in
        --detect)   MODE="detect"; shift ;;
        --install)  MODE="install"; shift ;;
        --once)     MODE="once"; shift ;;
        --daemon)   DAEMON=1; shift ;;
        --threads)  THREADS="${2:-}"; shift 2 ;;
        --worker)   WORKER="${2:-}"; shift 2 ;;
        --wallet)   WALLET="${2:-}"; shift 2 ;;
        --pool)     POOL="${2:-}"; shift 2 ;;
        --profile)  PROFILE="${2:-}"; shift 2 ;;
        -h|--help)  usage ;;
        *) die "argumen tidak dikenal: $1  (pakai --help)" ;;
    esac
done

# ------------------------------------------------------- deteksi sistem
detect_cpu() {
    if command -v nproc >/dev/null 2>&1; then
        nproc
    elif [ -r /proc/cpuinfo ]; then
        grep -c '^processor' /proc/cpuinfo
    else
        echo 1
    fi
}

detect_ram_gb() {
    local kb
    kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null)
    if [ -z "${kb:-}" ]; then
        echo 0; return
    fi
    # hormati cgroup limit (container / VM terbatas)
    local cg="/sys/fs/cgroup/memory.max"
    [ -r "$cg" ] || cg="/sys/fs/cgroup/memory/memory.limit_in_bytes"
    if [ -r "$cg" ]; then
        local lim; lim=$(cat "$cg" 2>/dev/null)
        case "$lim" in
            ''|max|*[!0-9]*) : ;;
            *) [ "$lim" -gt 0 ] 2>/dev/null && [ "$lim" -lt $((kb*1024)) ] && kb=$((lim/1024)) ;;
        esac
    fi
    echo $((kb / 1024 / 1024))
}

detect_avx512() {
    grep -qw avx512f /proc/cpuinfo 2>/dev/null && echo 1 || echo 0
}

detect_avx2() {
    grep -qw avx2 /proc/cpuinfo 2>/dev/null && echo 1 || echo 0
}

detect_hugepages() {
    awk '/^HugePages_Total:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0
}

detect_cpu_model() {
    local m
    m=$(awk -F': ' '/^model name/ {print $2; exit}' /proc/cpuinfo 2>/dev/null)
    [ -z "${m:-}" ] && m=$(awk -F': ' '/^Model/ {print $2; exit}' /proc/cpuinfo 2>/dev/null)
    echo "${m:-unknown}"
}

cpu_model_is_masked() {
    case "$1" in
        ''|unknown|"unknown "*|" "*|Virtual*|virtual*|QEMU*|KVM*) return 0 ;;
        *) return 1 ;;
    esac
}

# Hitung thread optimal dari vCPU + RAM.
# Mengisi THREADS_LIMITED_BY (dipanggil tanpa subshell supaya variabel terbaca).
pick_threads() {
    local cores="$1" ram_gb="$2" avx512="$3"
    local by_cpu=$((cores - RESERVED_CORES))
    [ "$by_cpu" -lt 1 ] && by_cpu=1

    local by_ram=$((ram_gb / RAM_PER_THREAD_GB))
    # sisakan 1 GiB untuk OS
    by_ram=$(( (ram_gb - 1) / RAM_PER_THREAD_GB ))
    [ "$by_ram" -lt 1 ] && by_ram=1

    local t=$by_cpu
    local limited="cpu"
    if [ "$by_ram" -lt "$t" ]; then
        t=$by_ram; limited="ram"
    fi

    # Tanpa AVX-512, thread sangat banyak tidak menambah hashrate
    # (memory bandwidth jenuh duluan) — pakai semua core tetap, tapi
    # jangan lewat plafon.
    [ "$t" -gt "$THREADS_CEILING" ] && t=$THREADS_CEILING

    THREADS_LIMITED_BY="$limited"
    THREADS_AUTO="$t"
}

# ---------------------------------------------------------------- binary
verify_binary() {
    [ -x "$BIN" ] || return 1
    local v; v=$("$BIN" --version 2>/dev/null | head -1)
    [ -n "$v" ] || return 1
    echo "$v"
}

ensure_binary() {
    mkdir -p "$BIN_DIR"
    if verify_binary >/dev/null; then
        return 0
    fi
    # binary di-vendor di repo ini (folder binary/) — tidak ambil dari repo lain
    local cand
    for cand in "$SCRIPT_DIR/binary/seine" "$SCRIPT_DIR/seine"; do
        if [ -f "$cand" ]; then
            cp -f "$cand" "$BIN" && chmod +x "$BIN"
            verify_binary >/dev/null && return 0
        fi
    done
    return 1
}

check_dev_fee_zero() {
    # Pakai control API seine untuk membaca dev_fee_percent.
    # Instance terpisah: data-dir sendiri, port acak, 1 thread, lalu langsung dibunuh.
    # API butuh bearer token yang seine tulis ke <data-dir>/control-api.cookie.
    local tmpd port reply pid rc=1 i tok cookie
    tmpd=$(mktemp -d)
    port=$(( 18000 + RANDOM % 2000 ))
    cookie="$tmpd/control-api.cookie"

    "$BIN" --address "$WALLET" --pool-url "$POOL" \
        --threads 1 --ui plain --no-auto-update --disable-update-check \
        --data-dir "$tmpd" --api-server --api-bind "127.0.0.1:${port}" \
        >"$tmpd/probe.log" 2>&1 &
    pid=$!

    for i in $(seq 1 30); do
        sleep 0.5
        kill -0 "$pid" 2>/dev/null || break
        [ -r "$cookie" ] || continue
        tok=$(tr -d '[:space:]' <"$cookie" 2>/dev/null)
        [ -n "$tok" ] || continue
        reply=$(curl -sf -m 2 -H "Authorization: Bearer ${tok}" \
            "http://127.0.0.1:${port}/v1/runtime/state" 2>/dev/null) || continue
        if printf '%s' "$reply" | grep -qE '"dev_fee_percent":[[:space:]]*0(\.0+)?[,}]'; then
            rc=0; break
        fi
    done

    kill -9 "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    rm -rf "$tmpd"
    return $rc
}

# ---------------------------------------------------------------- worker
rand_worker() {
    local alpha="abcdefghijkmnpqrstuvwxyz23456789"
    local out="" i
    # 4 huruf + 4 angka, contoh: mamiyou-kf7d3921
    for i in 1 2 3 4; do
        out="${out}${alpha:$((RANDOM % ${#alpha})):1}"
    done
    printf '%s-%s%04d' "$WORKER_PREFIX" "$out" $((RANDOM % 10000))
}

# ---------------------------------------------------------------- jalankan
start_miner() {
    mkdir -p "$LOG_DIR"
    local args=(
        --pool-url "$POOL"
        --address "${WALLET}.${WORKER}"
        --threads "$THREADS"
        --cpu-profile "$PROFILE"
    )
    log "start: ${BIN##*/} --threads ${THREADS} --cpu-profile ${PROFILE} worker=${WORKER}"
    if [ "$DAEMON" -eq 1 ]; then
        exec "$BIN" "${args[@]}" >>"$LOG" 2>&1
    fi
    "$BIN" "${args[@]}" >>"$LOG" 2>&1
}

# supervisor: restart kalau proses keluar, dengan backoff + deteksi crash-loop
supervise() {
    local fails=0 backoff=5 max_backoff=60
    trap 'log "dihentikan oleh sinyal"; [ -n "${MINER_PID:-}" ] && kill "$MINER_PID" 2>/dev/null; exit 0' INT TERM
    while :; do
        start_miner &
        MINER_PID=$!
        local started; started=$(date +%s)
        wait "$MINER_PID" 2>/dev/null
        local rc=$?
        MINER_PID=""
        local ran=$(( $(date +%s) - started ))

        if [ "$MODE" = "once" ]; then
            log "selesai (exit $rc)"
            return $rc
        fi

        # kalau jalan >5 menit, anggap sehat → reset backoff
        if [ "$ran" -ge 300 ]; then
            fails=0; backoff=5
            log "miner berhenti setelah ${ran}s (exit $rc) — restart"
        else
            fails=$((fails + 1))
            warn "miner mati cepat (${ran}s, exit $rc) — kegagalan ke-${fails}"
            if [ "$fails" -ge 5 ]; then
                die "gagal 5x berturut-turut. cek ${LOG}. berhenti supaya tidak spam pool."
            fi
            backoff=$(( backoff * 2 ))
            [ "$backoff" -gt "$max_backoff" ] && backoff=$max_backoff
            log "tunggu ${backoff}s sebelum restart"
        fi
        sleep "$backoff"
    done
}

# --------------------------------------------------------------- systemd
install_service() {
    [ "$(id -u)" -eq 0 ] || die "--install butuh root (sudo)."
    local unit=/etc/systemd/system/mamiku.service
    cat >"$unit" <<EOF
[Unit]
Description=mamiku BNT miner (zero dev fee)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${SCRIPT_DIR}/mamiku.sh --daemon --threads ${THREADS} --worker ${WORKER}
Restart=always
RestartSec=10
Nice=-5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now mamiku
    ok "service terpasang: systemctl status mamiku"
    systemctl --no-pager status mamiku | head -12
}

# ------------------------------------------------------------------ main
main() {
    need awk

    local cores ram avx512 avx2 huge model
    cores=$(detect_cpu)
    ram=$(detect_ram_gb)
    avx512=$(detect_avx512)
    avx2=$(detect_avx2)
    huge=$(detect_hugepages)
    model=$(detect_cpu_model)

    local auto_t limited_by
    pick_threads "$cores" "$ram" "$avx512"
    auto_t="$THREADS_AUTO"
    limited_by="$THREADS_LIMITED_BY"

    [ -z "$THREADS" ] && THREADS="$auto_t"
    [ -z "$WORKER" ]  && WORKER=$(rand_worker)

    if [ "$MODE" = "detect" ]; then
        printf '\n%s=== deteksi sistem ===%s\n' "$c_cyn" "$c_reset"
        printf '  vCPU            : %s\n' "$cores"
        printf '  RAM             : %s GiB\n' "$ram"
        printf '  CPU model       : %s\n' "$model"
        cpu_model_is_masked "$model" && printf '  %s(model di-mask hypervisor)%s\n' "$c_dim" "$c_reset"
        printf '  AVX2 / AVX-512  : %s / %s\n' \
            "$([ "$avx2" = 1 ] && echo ya || echo tidak)" \
            "$([ "$avx512" = 1 ] && echo ya || echo tidak)"
        printf '  HugePages       : %s\n' "$huge"
        printf '\n%s=== keputusan ===%s\n' "$c_cyn" "$c_reset"
        printf '  thread otomatis : %s  %s(dibatasi %s)%s\n' "$auto_t" "$c_dim" "$limited_by" "$c_reset"
        printf '  thread dipakai  : %s\n' "$THREADS"
        printf '  worker          : %s\n' "$WORKER"
        printf '  wallet          : %.12s…%s\n' "$WALLET" "${WALLET: -8}"
        printf '  pool            : %s\n' "$POOL"
        [ "$avx512" = 0 ] && printf '\n  %sCatatan: tanpa AVX-512, menambah thread melewati %s\n' \
            "$c_ylw" "$auto_t"
        [ "$avx512" = 0 ] && printf '  tidak menambah hashrate (memory bandwidth jenuh).%s\n' "$c_reset"
        printf '\n'
        exit 0
    fi

    printf '\n%s╭─ mamiku ─ BNT miner (zero dev fee)%s\n' "$c_cyn" "$c_reset"
    printf '│ vCPU %s · RAM %s GiB · thread %s · AVX-512 %s\n' \
        "$cores" "$ram" "$THREADS" "$([ "$avx512" = 1 ] && echo ya || echo tidak)"
    printf '│ worker %s\n' "$WORKER"
    printf '│ wallet %.10s…%s\n' "$WALLET" "${WALLET: -6}"
    printf '│ pool %s\n' "$POOL"
    printf '%s╰────────────────────────────────────────%s\n\n' "$c_cyn" "$c_reset"

    ensure_binary || die "binary seine tidak ditemukan di ${BIN_DIR} atau ${SCRIPT_DIR}/seine/. lihat README."

    local v; v=$(verify_binary) || die "binary tidak bisa dijalankan (arsitektur/glibc?)"
    ok "binary: $v"

    # pastikan patch 0 dev fee aktif
    if check_dev_fee_zero; then
        ok "dev fee: 0.0 (patch aktif)"
    else
        warn "tidak bisa memverifikasi dev fee via control API — lanjut."
        warn "kalau ragu, cek manual: strings bin/seine | grep dev_fee_percent"
    fi

    if [ "$MODE" = "install" ]; then
        install_service
        exit 0
    fi

    mkdir -p "$LOG_DIR"
    printf '%s\n' "$(date -Is) worker=$WORKER threads=$THREADS" >"$STATE_FILE"

    log "log: $LOG"
    supervise
}

main "$@"
