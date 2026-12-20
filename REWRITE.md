# MiniMonitor 0.2.1 — Swift + AppKit UI, C sampler core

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
| `Dashboard.swift` | Layout popover scrollable (`FlippedView`), CPU/GPU/Mem/Net, Ethernet + Wi-Fi sejajar, Storage, Power/Temp/Fan, drawer proses |
| `Views.swift` | Sparkline (60 titik = 2 menit, rata kanan), per-core CPU bars, pill bar, hairline, VoiceOver accessibility |
| `Theme.swift` | Palet adaptif Dark/Light, helper SF Symbol, diff-guarded setter |
| `LoginItem.swift` | Toggle Launch at Login via `SMAppService` |
| `CInterop.swift` | Konversi tuple C → nilai Swift (bounded NUL-safe), formatter C, `AtomicFlag` |
| `SystemMonitor.c/.h` | Sampler C (CPU/core, GPU, VM memory, 64-bit `NET_RT_IFLIST2` per-interface, `configd`, IOHID temp, AppleSMC fan, IOReport Energy Model, `libproc`) |
| `CoreHelpers.c` | Logika C murni lintas-platform (IOReport parser, unit scale, ring buffer, formatter) |
| `tests/test_core.c` | Unit test C untuk `CoreHelpers.c` (`./tests/run_tests.sh`) |
| `build.sh` | `clang -O3 -mcpu=apple-m4` + `swiftc -O -whole-module-optimization`, `strip`, `xattr -cr`, ad-hoc `codesign` |

## Fitur & Definisi Metrik

- **CPU & per-core:** Delta tick `host_processor_info` dengan pemisahan cluster E/P (`hw.perflevel0/1.logicalcpu`).
- **Memory:** Rumus Activity Monitor (`App + Wired + Compressed`), `Cache` = `external_page_count + purgeable_count`, `Free`, dan `Swap` (`vm.swapusage`). Satuan memori memakai **GiB (1024³)** dengan label `GB` mengikuti konvensi Activity Monitor macOS, sedangkan Storage memakai **GB desimal (1000³)**.
- **Network + Ethernet & Wi-Fi:** 64-bit `NET_RT_IFLIST2` dengan tracking traffic per interface (`ethInBps`/`ethOutBps` & `wifiInBps`/`wifiOutBps`). Baris Ethernet dan Wi-Fi tampil sejajar tanpa grafik duplikat; tooltip menampilkan throughput per jalur & Noise Wi-Fi.
- **SoC Power, Suhu, & Kipas:**
  - Suhu SoC dari IOHID (`tdie`/`mtr` sensor).
  - Daya paket SoC (CPU + GPU + ANE + DRAM) dari `libIOReport.dylib` (*Energy Model*, tanpa `sudo`).
  - Kecepatan kipas (RPM tertinggi dari semua kipas `F0Ac..FnAc`) via `AppleSMC`.
  - Kegagalan inisialisasi API privat dicatat sekali ke `os_log`.
- **Preferensi & Launch at Login:** Mode `Detailed Menu Bar` tersimpan di `UserDefaults`. Klik kanan ikon menu bar → **Launch at Login** (setelah app disalin ke `/Applications`).

## Build, Test & Instalasi ke `/Applications`

```sh
./tests/run_tests.sh
./build.sh
rm -rf /Applications/MiniMonitor.app
cp -R MiniMonitor.app /Applications/MiniMonitor.app
touch /Applications/MiniMonitor.app
open /Applications/MiniMonitor.app
```
