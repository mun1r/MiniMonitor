# MiniMonitor

Lightweight macOS menu bar system monitor built specifically for a Mac mini
M4 (arm64, macOS 15+). Swift + AppKit UI with a plain C sampler core.

The popover opens on a compact overview (CPU, GPU, memory, network,
storage, power/thermal, top processes). Each section is clickable and
drills down into a detail page:

- **System:** CPU P/E hotspot, GPU hotspot and SoC/PMU die temperature
  cards (plus SSD temperature), full-width CPU/GPU/memory charts,
  per-core bars, memory breakdown, uptime.
- **Network:** download/upload chart, session totals, Ethernet + Wi-Fi
  addresses (both shown at once when both are connected), and a built-in
  speed test using macOS `networkQuality`.
- **Disk:** volume usage and purgeable space, live read/write I/O chart
  with session totals, and NVMe SMART health (written/read TB,
  temperature, cycles, power-on hours).
- **Power:** System power history, SoC breakdown, adapter power, fan and
  thermal state.

## Build

```sh
./build.sh
open MiniMonitor.app
```

The build runs the pure-logic unit tests first, probes for the newest
`-mcpu=apple-m*` target your clang knows, and ad-hoc signs the app. Move
`MiniMonitor.app` to `/Applications` before enabling Launch at Login from
the right-click menu.

`MiniMonitor.app/Contents/Info.plist` and the app icon are tracked in git
on purpose: they are the app skeleton `build.sh` fills in. The binary and
code signature are gitignored build output.

## Notes

- The headline power figure is **System power** from AppleSMC (`PSTR`,
  whole-system draw). The SoC breakdown (package + CPU/GPU/ANE/DRAM) and
  adapter power (SMC `PDTR`) are shown separately on the Power detail
  page; when SMC is unavailable the overview falls back to SoC package
  power and labels it as such. On macOS 27 the IOReport Energy Model mJ
  rails stop updating for unentitled readers (CPU/ANE/DRAM freeze at
  0.00 W beside a live GPU rail), so on this M4 the breakdown reads the
  AppleCLPC driver's aggregate energy reports instead (report IDs from
  macmon's CLPC discovery, MIT); frozen or implausible samples show `--`,
  never a confident 0.00 W.
- Memory figures are GiB labeled GB, matching Activity Monitor; storage is
  decimal GB, matching Finder.
- Temperatures use a sensor mapping measured on this Mac mini M4 by
  probing all 1369 SMC keys and 40 IOHID temperature services across
  idle/gpu/disk/cpu phases. CPU P/E and GPU cards show the smoothed
  hotspot tier (SMC `Tp`/`Te`/`Tg`) with the representative-tier median
  and raw peak as sublabel; SoC/PMU die is the median of IOHID
  `PMU tdie*` (not a CPU temperature); SSD is the median of NAND + `TH*`.
  Power-gated GPU sentinels and constant/calibration sensors are
  filtered out, and unavailable readings show `--`, never 0. The
  overview/menu-bar CPU temperature is the hotter P/E hotspot, so it
  reads higher than the old SoC-die average. Fan speed is AppleSMC;
  all sensor access is private/read-only with graceful fallback.
- See `REWRITE.md` for architecture notes and `CHANGELOG.md` for history.
