# MiniMonitor

Lightweight macOS menu bar system monitor built specifically for a Mac mini
M4 (arm64, macOS 15+). Swift + AppKit UI with a plain C sampler core.

Shows CPU (total and per-core, E/P clusters), GPU utilization, memory with
an Activity Monitor-style breakdown, network throughput (aggregate plus
per-interface Ethernet/Wi-Fi), connection status for Ethernet and Wi-Fi at
the same time, SoC package power via IOReport, SoC temperature, fan RPM,
storage, and top processes by CPU and memory.

## Build

```sh
./build.sh
open MiniMonitor.app
```

The build runs the pure-logic unit tests first, probes for the newest
`-mcpu=apple-m*` target your clang knows, and ad-hoc signs the app. Move
`MiniMonitor.app` to `/Applications` before enabling Launch at Login from
the right-click menu.

## Notes

- Power is SoC package power (CPU+GPU+ANE+DRAM from the IOReport Energy
  Model), not wall power.
- Memory figures are GiB labeled GB, matching Activity Monitor; storage is
  decimal GB, matching Finder.
- Temperature and fan speed use private/read-only interfaces (IOHID,
  AppleSMC) with graceful fallback when unavailable.
- See `REWRITE.md` for architecture notes and `CHANGELOG.md` for history.
