# MiniMonitor — Swift + AppKit UI, C sampler core

Monitor sistem menu bar super-ringan untuk **Mac mini M4** (`arm64`, macOS 15+).

## Arsitektur

- **UI / App layer:** Swift + AppKit (tanpa SwiftUI, tanpa dependensi eksternal; runtime Swift sudah bawaan macOS).
- **Sampler core:** C murni ([`SystemMonitor.c`](SystemMonitor.c) + [`CoreHelpers.c`](CoreHelpers.c)) berjalan di serial queue QoS `.utility` (E-core friendly).
- **Seam C ↔ Swift:** Terisolasi di [`CInterop.swift`](CInterop.swift) (bounded `cString`, anti-NaN formatter, `AtomicFlag`).
- **Single-instance guard:** Memakai `flock()` di `main.swift` (bebas race condition); instance kedua otomatis mengaktifkan instance yang sudah berjalan lalu keluar.

## Struktur File

| File | Isi |
|---|---|
| `main.swift` | Entry point + `flock()` single-instance guard |
| `AppDelegate.swift` | Status item fixed-width, popover, `UserDefaults`, timer, sleep/wake, CoreWLAN |
| `Dashboard.swift` | Overview popover ringkas 6 baris yang bisa diklik (navigasi ke halaman detail), drawer proses, kontrol hover/klik |
| `DetailViews.swift` | 4 halaman detail: System, Network (+ speed test `networkQuality`), Disk + NVMe SMART, Power |
| `Views.swift` | Sparkline (60 titik = 2 menit pada cadence 2 dtk, rata kanan; chart power tanpa badge 2m karena titiknya ~5–6 dtk), per-core CPU bars, pill bar, hairline, VoiceOver accessibility |
| `Theme.swift` | Palet adaptif Dark/Light, helper SF Symbol, diff-guarded setter, helper layout (`pinToEdges`/`constrain`), warna threshold disk bersama |
| `LoginItem.swift` | Toggle Launch at Login via `SMAppService` |
| `CInterop.swift` | Konversi tuple C → nilai Swift (bounded NUL-safe), formatter C, `AtomicFlag` |
| `SystemMonitor.c/.h` | Sampler C (CPU/core, GPU, VM memory, 64-bit `NET_RT_IFLIST2` per-interface, `configd`, suhu IOHID/SMC terpetakan, AppleSMC fan/power, IOReport Energy Model + AppleCLPC aggregate reports, `libproc`) |
| `CoreHelpers.c` | Logika C murni lintas-platform (IOReport parser, unit scale, ring buffer, formatter termasuk validasi/format throughput speed test, presentasi power bersama + state lock/relock history power, tabel tier sensor suhu + agregasi/filter/smoothing + decoder SMC, state I/O disk per-driver + helper status/wear SMART) |
| `tests/test_core.c` | Unit test C untuk `CoreHelpers.c` (`./tests/run_tests.sh`) |
| `build.sh` | `clang -O3 -mcpu=apple-m4` + `swiftc -O -whole-module-optimization`, `strip`, `xattr -cr`, ad-hoc `codesign` |

## Fitur & Definisi Metrik

- **CPU & per-core:** Delta tick `host_processor_info` dengan pemisahan cluster E/P (`hw.perflevel0/1.logicalcpu`).
- **Memory:** Rumus Activity Monitor (`App + Wired + Compressed`), `Cache` = `external_page_count + purgeable_count`, `Free`, dan `Swap` (`vm.swapusage`). Satuan memori memakai **GiB (1024³)** dengan label `GB` mengikuti konvensi Activity Monitor macOS, sedangkan Storage memakai **GB desimal (1000³)**.
- **Network + Ethernet & Wi-Fi:** 64-bit `NET_RT_IFLIST2`; baris Ethernet dan Wi-Fi tampil sejajar (keduanya ditampilkan saat dua-duanya terhubung) tanpa grafik duplikat. Rate per-interface (`ethInBps`/`ethOutBps`, `wifiInBps`/`wifiOutBps`) dan kualitas link Wi-Fi (`wifiNoise`, `wifiTxRateMbps`) sudah disampling tapi belum ditampilkan — ditandai *reserved* di `SystemMonitor.h` untuk halaman Network berikutnya.
- **Power, Suhu, & Kipas:**
  - Angka power utama adalah **System power** dari AppleSMC (`PSTR`, daya seluruh sistem); bila SMC tidak tersedia, fallback ke daya paket SoC dan labelnya mengikuti sumbernya. Pemilihan sumber, label, dan severity berasal dari satu presentasi bersama (`mm_power_presentation` di `CoreHelpers.c`) yang dipakai menu bar (label ringkas `Sys`/`SoC`), overview, dan halaman Power, jadi watt tidak pernah berganti sumber diam-diam; bila kedua sumber tak menjawab, ketiganya menampilkan unavailable (`Pwr --W`/`Power --W`/`-- W`), bukan nilai basi/0. Ikon overview/detail memakai band beban 18/28 W yang sama untuk kedua figur berlabel (bukan batas termal; daya seluruh sistem mencapainya lebih dulu daripada paket SoC), dan unavailable berwarna netral, bukan hijau.
  - History power terkunci ke satu sumber berlabel di UI (System lebih dulu; label chart bisa berbeda dari headline saat sumber terkunci sedang gagal), titik hanya didorong saat power benar-benar diperbarui (~5 dtk popover terbuka, ~6 dtk background; 60 titik ≈ 5–6 menit, bukan 2 menit), kegagalan sumber terkunci menjadi gap `NAN`, dan setelah 3 update gagal berturut-turut dengan sumber lain hidup, history relock ke sumber itu dengan titik lama dibersihkan (tidak dilabel ulang). Tick UI 2 dtk dan force-refresh saat popover dibuka tidak mendorong titik/menghitung kegagalan. Wake/reset membersihkan history + kunci, jadi titik pertama setelah wake adalah sampel segar tunggal.
  - Adapter (`PDTR`) hanya berlabel "Plugged in" bila nilai positif membuktikannya; bacaan hilang tampil "Power unavailable" + `--`, tanpa klaim soal colokan (Mac mini tanpa baterai).
  - Rincian SoC (paket + CPU/GPU/ANE/DRAM) dari `libIOReport.dylib` tanpa `sudo`, dan daya adapter (`PDTR`) tampil di halaman detail Power. Di macOS 27 rail mJ *Energy Model* berhenti diperbarui untuk pembaca tanpa entitlement privat `com.apple.private.pmgr.nrg.reporting` (CPU/ANE/DRAM membeku di 0,00 W di samping rail GPU nJ yang tetap hidup; terukur di Mac ini saat CPU 99% / System 13,4 W), jadi di M4 standar ini (driver `AppleT8132CLPC`) rincian dibaca dari laporan energi agregat AppleCLPC (ID opaque dari penemuan CLPC macmon, MIT; semua nJ, paket adalah counter chip sendiri, bukan jumlah komponen). *Energy Model* tetap fallback di luar macOS 27/driver tak dikenal, dan sampel yang membeku (CPU/DRAM nol persis) atau melompat tak masuk akal (catch-up counter beku) ditolak sebagai `--`, bukan 0,00 W.
  - Suhu dari pemetaan terukur di Mac mini M4 ini (probe 1369 key SMC + 40 service IOHID, fase idle/gpu/disk/cpu), bukan substring: kartu CPU P/E hotspot dan GPU hotspot = max tier hotspot SMC (`Tp`/`Te`/`Tg`) dengan smoothing trailing-mean (P 10 dtk, E/GPU 5 dtk), sublabel median tier representatif + raw peak; SoC/PMU die = median IOHID `PMU tdie1..14` (bukan suhu CPU; `PMU2 tdie*` keluarga terpisah, fallback SMC `TPD*`/`TRD*`); SSD = median NAND + `TH*`. Tier tengah duplikat offset tidak pernah dicampur dengan tier lain (hanya fallback berlabel), sentinel GPU power-gated (−4,5/0,8 °C) dan sensor konstan/kalibrasi (`tcal`, `Ta*`/`Tz*`) disaring, dan bacaan tak tersedia tampil `--`, bukan 0. Enumerasi key SMC (`#KEY` + key-by-index) dan service IOHID diulang berkala/retry/wake; koneksi SMC tidak lagi bergantung keberhasilan baca fan. Angka suhu CPU di overview/menu bar = hotspot P/E terpanas, jadi lebih tinggi dari rata-rata die SoC lama. Pemetaan key per-core persis belum terbukti; label kartu adalah hotspot cluster.
  - Kecepatan kipas (RPM tertinggi dari semua kipas `F0Ac..FnAc`) via `AppleSMC`.
  - Kegagalan inisialisasi API privat dicatat sekali ke `os_log`.
- **Disk & SMART:** Pemakaian volume root + ruang purgeable (badge format/lokasi dibaca dari volume via CFURL, dihilangkan bila tak diketahui — tidak pernah hardcode APFS/Internal). I/O baca/tulis live + total sesi mencakup **semua drive fisik non-virtual** (eksternal USB/Thunderbolt termasuk, disk image tidak), dengan identitas per-driver (`IORegistryEntryGetRegistryEntryID` pada `IOBlockStorageDriver`) dan baseline sesi per driver sejak launch/first-seen: plug/unplug tidak menghapus byte sesi, counter reset mempertahankan segmen sebelumnya, dan rate tampil `N/A` + gap grafik (bukan 0 B/s palsu) pada sampel pertama, wake, perubahan set driver, reset, atau gap panjang. SMART NVMe (`IONVMeSMARTInterface`) diikat ke **SSD internal saja** lewat `Physical Interconnect Location == Internal` dari Protocol Characteristics yang dicari melalui parent registry (fallback properti top-level controller), dideduplikasi per registry ID dan dikelompokkan ancestor/descendant (controller + block device = satu drive fisik); bila beberapa drive internal berbeda tersisa, hanya grup Apple Fabric tunggal yang diterima, selain itu unavailable. Ditampilkan model (tanpa serial), status, TBW/TBR, suhu, *wear remaining* (= 100 − percentage used, bukan skor kesehatan umum), available spare + threshold, media errors, siklus, dan jam nyala; status OK hanya bila critical warning 0, media errors 0, spare ≥ threshold, dan percentage used < 100. Counter 128-bit disaturasi ke `UINT64_MAX`. Sampling on-demand saat halaman detail Disk dibuka, dengan throttle percobaan SMART 60 detik yang tidak bisa dilewati dengan membuka ulang halaman (percobaan pertama tetap langsung).
- **Speed test (`networkQuality -c`, interface default tanpa `-I`):** stdout/stderr dikuras bersamaan sejak launch dengan capture terbatas (stdout 1 MB, stderr 64 KB; kelebihan dibuang) sehingga child tidak bisa deadlock di pipe penuh atau menumbuhkan memori tanpa batas. Tombol berjalan berlabel **Cancel**, lalu **Cancelling…** non-aktif sampai proses benar-benar exit/reap, jadi dua test tidak pernah tumpang tindih; menutup popover, sleep, atau quit membatalkan test (quit langsung SIGKILL bila masih hidup), dan membuka lagi saat proses lama masih exiting mengadopsi run yang sedang cancelling, bukan menampilkan Running basi atau memulai test kedua. Timeout eksternal 120 detik untuk seluruh child termasuk fetch konfigurasi (run paralel default normalnya ±15–20 detik; Cancel tersedia selama berjalan; opsi `-M` milik tool sengaja tidak dipakai karena mengubah semantik durasi test) meng-terminate child macet dan eskalasi ke SIGKILL setelah 5 detik. `terminationStatus`/`terminationReason` diperiksa, kegagalan JSON `error_code`/`error_domain` dilaporkan walau exit 0, dan output parsial dari run gagal tidak pernah ditampilkan sebagai hasil. State cancelled/timed-out/launch-failed/process-failed/invalid-output dibedakan, dan hasil sebelumnya hanya tetap tampil sebagai "last …". Hasil dilabeli `interface_name` yang benar-benar teruji (nama Ethernet/Wi-Fi hanya bila cocok persis dengan interface terhubung saat ini dari sampler; selain itu nama mentah, atau "interface unknown" bila field hilang — field JSON memang tergantung hasil run menurut man page, jadi ketiadaannya tidak membatalkan throughput). Throughput bit/detik dikonversi ke Mbps dengan presisi adaptif (`<0.01`, dua desimal di bawah 1, satu desimal di bawah 10, integer di atasnya) sehingga nilai positif tidak pernah tampil 0; validasi/format murninya di `CoreHelpers.c` dan teruji unit.
- **Preferensi & Launch at Login:** Mode `Detailed Menu Bar` tersimpan di `UserDefaults`. Klik kanan ikon menu bar → **Launch at Login** (setelah app disalin ke `/Applications`).

`MiniMonitor.app/Contents/Info.plist` dan `AppIcon.icns` sengaja ter-track di git sebagai skeleton app yang diisi `build.sh`; binary dan `_CodeSignature` adalah output build yang di-gitignore.

## Build, Test & Instalasi ke `/Applications`

```sh
./tests/run_tests.sh
./build.sh
rm -rf /Applications/MiniMonitor.app
cp -R MiniMonitor.app /Applications/MiniMonitor.app
touch /Applications/MiniMonitor.app
open /Applications/MiniMonitor.app
```
