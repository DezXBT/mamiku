# mamiku — BNT miner (zero dev fee)

Miner Blocknet (BNT) untuk CPU, dijalankan **manual** di VPS/mesin Lo sendiri.
Binary `seine v0.3.1` sudah dipatch — **dev fee 0%**, tidak ada potongan ke
developer upstream.

```
auto deteksi sistem  → pilih jumlah thread yang pas
wallet otomatis      → tertanam di script, tinggal jalan
worker name acak     → mamiyou-<huruf><angka>
auto restart         → miner mati, hidup lagi sendiri
```

---

## Quick start

```bash
git clone https://github.com/agenticspring/mamiku.git
cd mamiku
chmod +x mamiku.sh
./mamiku.sh
```

Selesai. Miner jalan di foreground dengan auto-restart. Ctrl-C untuk berhenti.

Kalau mau lihat dulu keputusannya tanpa mining:

```bash
./mamiku.sh --detect
```

Contoh output:

```
=== deteksi sistem ===
  vCPU            : 8
  RAM             : 32 GiB
  CPU model       : AMD EPYC 9K65 192-Core
  AVX2 / AVX-512  : ya / ya
  HugePages       : 0

=== keputusan ===
  thread otomatis : 6  (dibatasi cpu)
  thread dipakai  : 6
  worker          : mamiyou-kf7d3921
  wallet          : PLMGsifmTC9Z…Ty637GQc
  pool            : bntpool.com:3333
```

---

## Pilihan

| Flag | Arti |
|---|---|
| `--detect` | Tampilkan deteksi sistem + keputusan thread, lalu keluar |
| `--threads N` | Paksa jumlah thread (default: otomatis) |
| `--worker NAMA` | Paksa worker name (default: `mamiyou-` + acak) |
| `--wallet ALAMAT` | Ganti wallet tujuan |
| `--pool HOST:PORT` | Ganti pool (default `bntpool.com:3333`) |
| `--profile P` | `throughput` (default), `balanced`, `efficiency` |
| `--once` | Jalan sekali, tanpa auto-restart |
| `--install` | Pasang sebagai systemd service (butuh root) |
| `--daemon` | Mode untuk systemd (tanpa supervisor internal) |

Contoh:

```bash
./mamiku.sh --threads 16              # paksa 16 thread
./mamiku.sh --worker rig-jakarta1     # worker name tetap
sudo ./mamiku.sh --install            # jadi service, auto start saat boot
```

---

## Cara thread dipilih

Satu thread CPU membutuhkan **~2 GiB RAM**, dan Argon2id itu *memory-bandwidth
bound* — jadi menambah thread melewati titik jenuh tidak menambah hashrate.

Algoritma:

```
by_cpu = vCPU - 2                    # sisakan 2 core untuk OS
by_ram = (RAM_GiB - 1) / 2           # 2 GiB per thread, sisakan 1 GiB
thread = min(by_cpu, by_ram, 128)
```

Kalau RM yang jadi penghalang, script memberi tahu (`dibatasi ram`).

RAM dibaca dengan menghormati cgroup limit, jadi di container yang dibatasi
script memakai angka container, bukan angka host.

### Catatan penting soal AVX-512

Kalau CPU **tidak** punya AVX-512 (hanya AVX2), menambah thread di atas ~1/4
jumlah core hampir tidak menambah hashrate. Ini karena bandwidth memori satu
socket sudah jenuh. Script tetap memakai thread sesuai rumus di atas karena
tidak ada ruginya, tapi jangan berharap linear.

Angka nyata yang pernah diukur:

```
64 vCPU, hanya AVX2, no hugepages:
  16 thread  → 19.5 H/s
  56 thread  → 26.0 H/s   (tidak linear)
```

Sementara instance 2 vCPU dengan AVX-512 bisa 1–2 H/s — per-core jauh lebih
efisien. Jadi banyak mesin kecil sering mengalahkan satu mesin besar.

---

## Auto restart

Supervisor di dalam script:

- miner berhenti setelah **>5 menit** jalan → dianggap sehat, restart langsung
- miner mati **cepat** → backoff 5s → 10s → 20s → 40s → maksimal 60s
- gagal **5x berturut-turut** → berhenti dengan pesan, supaya tidak spam pool

Log: `logs/miner.log`

Kalau mau supervisor systemd yang lebih kuat, pakai `--install`.

---

## Zero dev fee — sudah 0 permanen di dalam binary

Binary `binary/seine` di repo ini **sudah dikompilasi** dari source yang dipatch
(`src/dev_fee.rs`: `DEV_FEE_PERCENT` diubah `2.0` → `0.0`).

Artinya: **tidak ada langkah patch setelah download.** Lo clone, jalan, langsung
mining dengan dev fee 0. Tidak ada yang perlu dirubah, tidak ada build ulang,
tidak ada yang perlu diingat nanti.

Script memverifikasi dengan **hash** (instan, offline, tanpa menjalankan miner
kedua). Kalau binary Lo berbeda hash-nya, script berhenti dan memberi tahu —
supaya Lo tidak diam-diam mining ke address dev.

```
✔ binary: seine v0.3.1
✔ dev fee: 0.0 (patch aktif)
```

Hash yang harus cocok:

```
md5     57ce0c8fcd95bac9ef1eb4054cb59221
sha256  03bf080459fc553ebad26ee0aca7d4d938d71502bf7df1cd60be8df379e81f9a
size    13374200 bytes
```

Script juga menjalankan miner dengan `--no-auto-update --disable-update-check`,
jadi binary patched Lo **tidak akan ditimpa** versi resmi yang dev fee-nya 2%.

Verifikasi manual kalau mau lihat sendiri angkanya:

```bash
./binary/seine --address <wallet> --pool-url bntpool.com:3333 --threads 1 \
  --data-dir /tmp/c --api-server --api-bind 127.0.0.1:9999 --ui plain
# terminal lain:
TOK=$(cat /tmp/c/control-api.cookie)
curl -H "Authorization: Bearer $TOK" http://127.0.0.1:9999/v1/runtime/state
# cari: "dev_fee_percent":0.0
```

Catatan: `strings binary/seine | grep SEiNEceu` tetap menemukan address dev-fee.
Itu normal — constant string-nya masih ada di binary, yang berubah adalah
persentasenya (0.0), sehingga address itu tidak pernah dipakai.

---

## Hugepages (opsional)

Kalau RAM besar dan mau sedikit lebih cepat:

```bash
sudo sysctl -w vm.nr_hugepages=2048      # ~1024 per worker (2 MiB each)
```

Kalau miner menulis peringatan `MAP_HUGETLB unavailable`, itu artinya hugepages
belum direservasi — mining tetap jalan, hanya sedikit lebih lambat.

---

## Syarat

- Linux **x86_64**
- glibc **≥ 2.39** (binary di-build di moderner distro)
- curl (untuk verifikasi dev fee)
- RAM ≥ 2 GiB per thread

Cek glibc:

```bash
ldd --version | head -1
```

Kalau glibc Lo lebih lama dari 2.39, binary akan gagal dengan
`GLIBC_2.39 not found`. Solusinya: jalankan di distro lebih baru, atau
build ulang seine dari source dengan patch yang sama.

---

## Wallet

```
PLMGsifmTC9Zn5pHqcMkbayvzSG3SBX6vAwJts3KQCwfGRsznpv2qdyCFyRpnh46TwcQu8mLEu1CVdHdQzsx7Ty637GQc
```

Reward masuk langsung ke wallet ini. Cek hasil di
`https://bntpool.com/api/miner/<wallet>`.

Ganti dengan `--wallet`, atau edit `WALLET_DEFAULT` di baris atas script.

---

## Struktur

```
mamiku/
├── mamiku.sh          # script utama
├── binary/
│   └── seine          # seine v0.3.1, dev fee 0
├── logs/              # dibuat otomatis
└── bin/               # salinan kerja binary
```

---

## Lisensi

`seine` upstream: BSD-3-Clause, <https://github.com/zpalmtree/seine>.
Patch dev fee diterapkan pada build di repo ini.
