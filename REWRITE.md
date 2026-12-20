# MiniMonitor 0.1.4 — Swift + AppKit UI, C sampler core

## Pilihan bahasa

**Swift + AppKit** untuk app/UI layer, **C** untuk sampler core
(`SystemMonitor.c/.h`, diperluas dengan per-core CPU, breakdown memori,
primary + Ethernet configd, IOHID temp, dan IOReport Energy Model).

Kenapa kombinasi ini yang paling minim overhead sekaligus mudah dirawat:

- Overhead runtime Swift untuk app menu bar praktis nol: runtime-nya sudah
  bagian dari macOS sejak 10.14.5 (ABI stabil, tidak ada yang perlu
  dibundel), dan pekerjaan beratnya — sampling tiap 2–3 detik — tetap kode
  C yang sama persis. Yang berubah hanya kode yang menggambar popover dan
  mengatur timer, yang berjalan sesekali dan tetap diff-guarded.
- AppKit (bukan SwiftUI) memberi kontrol penuh atas popover, klik kanan,
  dan lebar status item tanpa overhead layout deklaratif.
- Sampler tidak ditulis ulang ke Swift karena isinya IOKit, libproc,
  `host_processor_info`, serta API temperatur IOHID dan `libIOReport.dylib`
  lewat `dlopen`. Versi Swift-nya akan didominasi unsafe pointer dan justru
  lebih sulit dirawat serta berisiko regresi, tanpa keuntungan performa.
- Rust/Zig overhead-nya mirip, tapi binding AppKit/CoreWLAN dan toolchain
  build-nya jauh lebih ribet untuk app sekecil ini. Go/Electron membawa
  runtime besar. C++ tidak memberi keuntungan perawatan yang berarti.

## Struktur file

| File | Isi |
|---|---|
| `main.swift` | Entry point (9 baris) |
| `AppDelegate.swift` | Status item, popover, timer, warmup, sleep/wake, CoreWLAN |
| `Dashboard.swift` | Layout popover + update UI dari snapshot |
| `Views.swift` | Sparkline, per-core CPU bars, pill bar, hairline |
| `Theme.swift` | Palet adaptif, helper SF Symbol, diff-guarded setter, builder stack |
| `LoginItem.swift` | Toggle Launch at Login (SMAppService, macOS 15+) |
| `CInterop.swift` | Satu-satunya seam ke C: konversi tuple array C → nilai Swift, formatter C, `AtomicFlag` |
| `SystemMonitor.c/.h` | Sampler core C (CPU/core, GPU, VM memory, NET_RT_IFLIST2, configd, IOHID, IOReport, libproc) |
| `build.sh` | clang (`-O3 -mcpu=apple-m4`) untuk core C, swiftc untuk app layer, `xattr -cr` + ad-hoc codesign |

Model threading sama persis dengan versi Objective-C: sampler queue serial
QoS utility adalah satu-satunya tempat monitor C disentuh (termasuk
CoreWLAN), main thread pemilik UI, `popoverSession` menjaga completion
async dari buka sebelumnya, dan satu flag thread-safe
(`includeProcesses`) yang menyeberang antar thread.

## Perilaku yang dipertahankan

Riwayat satu jadwal dan direset saat popover dibuka/bangun, warmup
jaringan menimpa titik terakhir tanpa menggeser baseline, warmup proses
terpisah, drawer tidak me-restart timer, popover tampil dari snapshot
terakhir dan sample async, fallback daya yang jujur, `wifiIPAddress`
khusus interface Wi-Fi, grafik rata kanan, lebar status item tetap
mengikuti sensor yang tersedia.

Ukuran binary tetap kecil (~230 KB) tanpa dependensi tambahan. CPU dan
memori saat idle ditentukan sampler C yang sama.

## Build & instalasi ke `/Applications`

```sh
./build.sh
rm -rf /Applications/MiniMonitor.app
cp -R MiniMonitor.app /Applications/MiniMonitor.app
open /Applications/MiniMonitor.app
```

Butuh Xcode / Command Line Tools dengan `swiftc` dan `clang`. Target build
khusus **Mac mini M4 (`arm64-apple-macosx15.0`, `-mcpu=apple-m4`)**; tidak
membangun slice Intel atau universal binary (`lipo`).

## Launch at login

Klik kanan ikon menu bar → **Launch at Login**. Menggunakan `SMAppService`
(muncul di System Settings > General > Login Items & Extensions). Pastikan
`MiniMonitor.app` sudah disalin ke `/Applications` terlebih dahulu agar
registrasi login item stabil.

## Per-core/cluster CPU & breakdown memori (2.2.0)

- Bar per core di bawah baris CPU, dari delta tick `host_processor_info`
  yang sama dengan CPU total. Jumlah P/E core dari
  `hw.perflevel0.logicalcpu` (Performance) dan `hw.perflevel1.logicalcpu`
  (Efficiency), hanya dipakai bila jumlahnya sama dengan total logical CPU.
  Rata-rata cluster mengasumsikan urutan indeks Mach E-core dulu baru
  P-core, seperti pengelompokan di Activity Monitor. Verifikasi di Mac:
  jalankan beban satu thread interaktif (mis. `yes > /dev/null` di
  Terminal), bar yang menyala harusnya di kelompok kanan (P) dan rata-rata
  P naik; beban background QoS rendah menyalakan kelompok kiri (E).
- Breakdown memori di bawah baris Memory: App + Wired + Compressed adalah
  "Memory Used" (rumus Activity Monitor), Cache adalah file-backed +
  purgeable pages (`external_page_count + purgeable_count`), Free adalah
  `free_count`, Swap dari `vm.swapusage`. Semua dari sample
  `vm_statistics64` yang sama, tanpa syscall tambahan.

## Baris koneksi adaptif (2.2.1)

Baris di bawah Network mengikuti interface primary (default route) dari
`State:/Network/Global/IPv4` -> `PrimaryInterface`, bukan selalu Wi-Fi.
Tipe interface dari `SCNetworkInterfaceGetInterfaceType`
(IEEE80211/Ethernet/WWAN). Kalau primary-nya Ethernet, baris menampilkan
ikon kabel, label "Ethernet", link speed dari `ifi_baudrate`, dan grafik
throughput; detail expandable tetap menyebut status Wi-Fi. Kalau primary
Wi-Fi, tampil seperti sebelumnya (RSSI + grafik sinyal). Interface primary
juga diprioritaskan saat memilih IP yang ditampilkan, menggantikan heuristik
traffic semata.

## Optimasi Mac mini M4 (2.3.0)

Target personal: Mac mini M4, Ethernet, tanpa baterai.

- Build: arm64 saja, deployment target macOS 15.0 (M4 mini tidak bisa
  menjalankan yang lebih lama), C core `-O3 -mcpu=apple-m4` dengan probe
  fallback ke apple-m3/m2/m1 bila toolchain belum mengenalnya, Swift
  `-O -whole-module-optimization`, linker `-dead_strip`.
- Fallback macOS 12 dibuang: Launch at Login sekarang SMAppService saja
  (LaunchAgent plist dihapus), cek `#available` yang selalu benar dihapus.
- CoreWLAN: bila Wi-Fi mati, hanya `powerOn()` yang dibaca; RSSI/noise/
  tx-rate tidak di-query (kasus umum di desktop Ethernet).
- SCDynamicStore dibuat sekali dan dipakai ulang; tipe interface primary
  di-cache per nama BSD, jadi `SCNetworkInterfaceCopyAll` hanya jalan saat
  interface primary berganti.
- Baris daya di desktop menampilkan suhu SoC (mis. `52°C SoC`) menggantikan
  "AC Power" yang tidak informatif. Watt sistem tetap tidak tersedia di
  Mac mini karena tidak ada service AppleSmartBattery; itu butuh IOReport.
- Yang sengaja tidak diubah: interval sampling (3 dtk menu bar, 2 dtk
  popover) dan definisi metrik. Overhead app ini didominasi wakeup timer,
  bukan komputasi, jadi `-mcpu` lebih soal binary yang tepat sasaran
  daripada penghematan CPU yang terukur.

## Ethernet + Wi-Fi bersamaan & power IOReport (2.4.0)

- Baris koneksi utama mengikuti interface primary; interface satunya
  (Ethernet atau Wi-Fi) tampil sebagai baris sekunder kecil bila keduanya
  terhubung. Ethernet terdeteksi dari tipe SystemConfiguration, bukan nama.
- Power SoC di Mac mini dari IOReport "Energy Model" (libIOReport.dylib
  via dlopen/dlsym, tanpa sudo, jalur yang sama dengan powermetrics/macmon).
  Channel: `*CPU Energy`, `GPU Energy` (fallback `GPU`), `ANE*`, `DRAM*`;
  unit per channel dibaca dari `IOReportChannelGetUnitLabel` karena GPU
  melaporkan nJ sedangkan CPU/ANE/DRAM mJ. Watt = delta energi / delta
  waktu, di-sample mengikuti throttle power yang ada (5-6 detik).
  Total yang ditampilkan adalah CPU+GPU+ANE+DRAM (package power), bukan
  konsumsi dinding; breakdown-nya ada di tooltip. Bila channel tidak
  ter-update untuk pembaca unprivileged (dilaporkan di sebagian versi
  macOS), power ditandai tidak tersedia dan baris kembali menampilkan
  suhu SoC, bukan 0.0W.
