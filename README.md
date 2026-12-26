# MiniMonitor

A minimal, native macOS menu bar monitor for **Mac mini (M4)**. Keep the menu bar quiet and open detailed system information only when you need it.

[![CI](https://github.com/mun1r/MiniMonitor/actions/workflows/ci.yml/badge.svg)](https://github.com/mun1r/MiniMonitor/actions/workflows/ci.yml)

Built with Swift, AppKit and a modular C sampler. No third-party runtime dependencies.

## At a glance

- **Icon-only menu bar.** The icon stays monochrome when thermal state is Nominal and tints yellow/orange/red only above Nominal. CPU and memory readings stay in the popover.
- **Details on demand.** Separate CPU and Memory pages, plus Network, Storage, and Thermal & Power. Click a row to see its details.
- **Low-overhead background sampling.** Per-core CPU usage and CPU process enumeration are enabled only on the CPU page; top memory process groups are sampled only on the Memory Processes sub-page; disk activity and SMART details are sampled when needed.
- **Optional notifications.** Alerts are off by default. Enable them from the menu bar icon’s contextual menu with notification permission.
- **Keep Awake.** One opt-in toggle in the same menu prevents automatic system sleep using native macOS power management. The display may still sleep, manual sleep remains possible, and quitting MiniMonitor ends the request. It starts off on every launch.
- **Accessible.** VoiceOver, Full Keyboard Access, Increase Contrast, and Differentiate Without Color. The icon uses distinct shapes when color alone is insufficient.

## What it monitors

| Page | Information |
| --- | --- |
| CPU | CPU Usage, history, per-core usage (visually grouped by hardware E/P cluster when reported), load average (1, 5, and 15 min), top CPU processes and uptime |
| Memory | Memory Pressure (click to view Top 10 app groups by physical footprint, aggregated across `.app` bundles on demand), Physical Memory, Memory Used, App Memory, Wired Memory, Compressed, Cached Files, Swap Used, Swap Allocated and history |
| Network | Download and upload rates, session totals, Ethernet and Wi-Fi IPv4 addresses, and an on-demand speed test using `networkQuality` |
| Storage | Startup disk capacity and purgeable space, all physical-drive read/write activity, compact internal SSD SMART status (`Verified`, with error details only when unhealthy) and mounted External Volumes (on demand) |
| Thermal & Power | macOS thermal state, System or SoC Power (source explicitly labeled), power history, and AC Power readings |

CPU Usage is normalized across the whole CPU; process percentages use 100% per logical core. Load average is not a percentage. Memory values use binary units with GB/MB/KB labels; storage capacity, session totals and transfer rates use decimal units.

### Thermal state

The icon reflects Apple's [`ProcessInfo.ThermalState`](https://developer.apple.com/documentation/foundation/processinfo/thermalstate-swift.enum):

| State | Menu Bar Icon | Popover Status |
| --- | --- | --- |
| Nominal | Monochrome (template) | Green |
| Fair | Yellow | Yellow |
| Serious | Orange | Orange |
| Critical | Red | Red |
| Unknown (unavailable or future value) | Neutral gray | Neutral gray |

Thermal state is not a temperature reading or a measurement of clock speed. System Power and SoC Power are different quantities, not interchangeable. Power and SMART use hardware-dependent interfaces (including private AppleSMC/IOReport power interfaces) and may be unavailable. MiniMonitor does not estimate chip temperatures, GPU utilization, fan RPM or individual power rails. Missing readings are explicitly marked unavailable rather than displayed as invented zeros.

## Build and run

**Requirements:** Mac with Apple silicon (target: M4), macOS 27, and Xcode 27 or its Command Line Tools. Install the tools with `xcode-select --install` if necessary. Intel Macs and older macOS versions are not supported.

Quit an existing instance first, then run:

```sh
git clone https://github.com/mun1r/MiniMonitor.git
cd MiniMonitor
./build.sh && open MiniMonitor.app
```

The build runs C tests (ASan/UBSan), macOS sampler smoke tests and Swift unit tests; compiles the app, ad-hoc signs and verifies a staged bundle, then replaces the local build. The default CPU target is `apple-m4`; `MINIMONITOR_MCPU=apple-m1` through `apple-m4` is available for explicit overrides.

To install, quit MiniMonitor and copy `MiniMonitor.app` to **Applications** using Finder. Confirm replacement if an older copy is installed, then open the installed app. Control-click the menu bar icon to use **Open at Login**. If necessary, manage approval in **System Settings > General > Login Items & Extensions**.

If the icon is hidden, check **System Settings > Menu Bar**. The contextual menu shows the version, build and source commit.

## Benchmark and testing

Run a safe A/B benchmark on a Mac mini M4 from the repository root (Python 3.9+; quit the running app first):

```sh
git fetch origin main
python3 tests/benchmark_minimonitor_m4.py
```

The default compares the historical optimized baseline with committed `HEAD`. Override `--before` and `--after` for other revisions. It measures app CPU time, resident memory and physical footprint alongside independent sensor checks. Temporary worktrees are isolated; no installation or sudo is needed. Resource and sensor measurements have separate windows. The benchmark records freshness and availability, not absolute calibration of all hardware sensors.

For CPU/Memory detail, load profiles, Alerts verification, raw output files, and interpretation, see the [benchmark guide](tests/BENCHMARK.md). CI builds and validates helpers and synthetic checks; physical hardware benchmarking is manual.

## Documentation

- [Benchmark guide](tests/BENCHMARK.md) — reproducible resource and sensor checks.
- [Architecture and implementation notes](REWRITE.md) — sampler lifecycle, sources and metric definitions.
- [Changelog](CHANGELOG.md) — release history.
- Apple references: [Activity Monitor CPU](https://support.apple.com/guide/activity-monitor/view-cpu-activity-actmntr43452/mac), [Activity Monitor Memory](https://support.apple.com/guide/activity-monitor/actmntr1004/mac), [Login Items & Extensions](https://support.apple.com/guide/mac-help/mtusr003/mac).

## License

MiniMonitor is released under the [MIT License](LICENSE). Third-party
attributions are listed in [NOTICE](NOTICE).
