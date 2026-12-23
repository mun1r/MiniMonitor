# MiniMonitor

Lightweight macOS menu bar system monitor built specifically for a Mac mini
M4 (arm64, macOS 15+). Swift + AppKit UI with a plain C sampler core.

The popover opens on a compact overview (CPU, GPU, memory, network,
storage, power/thermal). Network, storage, and power
are aligned one-line rows; normal secondary detail (Eth/Wi-Fi summary,
fan RPM, thermal Normal) lives on the detail pages, while abnormal
network/thermal states stay visible in the row. Each section is clickable and
drills down into a detail page. Reopening within 30 seconds restores
the last detail page (sleep clears the restore). The header (Back/title)
and footer (Activity Monitor/Quit) stay visible while only the page body
scrolls on short displays.

- **System:** full-width CPU/GPU/memory charts, memory breakdown,
  uptime.
- **Network:** download/upload chart, session totals, Ethernet + Wi-Fi
  addresses (both shown at once when both are connected), and a built-in
  speed test using macOS `networkQuality` (result labeled with the
  interface it actually tested).
- **Disk:** root-volume usage and purgeable space (format/location badges
  read from the volume, omitted when unknown), live read/write I/O chart
  with session totals across all physical non-virtual drives, and NVMe
  SMART bound to the internal SSD (model, status, written/read TB,
  temperature, wear remaining, available spare, media errors, cycles,
  power-on hours).
- **Power:** labeled System/SoC headline power with source-labeled
  history chart, SoC breakdown, adapter power, and a compact Thermal
  section (CPU P/E hotspot, GPU hotspot, SoC/PMU die, and SSD
  temperatures as one-line rows on the SoC-breakdown grid, with a
  small middle column naming median/peak, PMU2, fallback source, or
  unavailable reason, a footnote naming the averaging windows, plus
  fan speed and thermal state).
- **Alerts (opt-in, off by default):** the options menu's **Alerts**
  toggle asks for notification permission when first turned on, then
  posts a local notification for sustained thermal Serious/Critical,
  sustained memory-pressure Warning/Critical, a root volume at or
  above 90% used, internal-SSD SMART worsening, and a stable
  Ethernet/Wi-Fi connection or IPv4 change. Anti-spam rules
  (consecutive samples, hysteresis, per-category cooldowns, silent
  first baselines, network debounce) live in the pure decision
  engine in `PureLogic.swift`.

## Build

Quit any running MiniMonitor first (the single-instance guard would
otherwise just reactivate the old copy), then from the repo folder:

```sh
test -f ./build.sh && ./build.sh && rm -rf /Applications/MiniMonitor.app.new && cp -R MiniMonitor.app /Applications/MiniMonitor.app.new && rm -rf /Applications/MiniMonitor.app && mv /Applications/MiniMonitor.app.new /Applications/MiniMonitor.app && touch /Applications/MiniMonitor.app && open /Applications/MiniMonitor.app
```

The build runs the unit tests first (C pure logic under ASan/UBSan,
findings fatal; Swift pure logic in `PureLogic.swift` via
`tests/test_pure.swift`, required on macOS), targets
`-mcpu=apple-m4` exactly (a clang that cannot target it fails the
build instead of silently falling back; `MINIMONITOR_MCPU=apple-m1`
through `apple-m4` overrides explicitly with a warning), takes an
atomic build lock so two builds cannot race the staging swap, and
builds the new bundle in a staging directory inside the repo. The
staged `Info.plist` also records the short source commit
(`MMBuildCommit`, `-dirty` when the tree is dirty); the right-click
menu (right-click the status item) shows
`MiniMonitor 0.5.0 (12) · <commit>` so the
running build is identifiable. If the fallback swap cannot prove the previous
bundle was restored, the backup is preserved and its path plus the
manual restore command are printed instead of being deleted. The staged bundle is
stripped, ad-hoc signed, and verified with
`codesign --verify --deep --strict` before it is swapped into
`MiniMonitor.app`, so a failed or interrupted build leaves the previous
bundle untouched and says so. Move `MiniMonitor.app` to `/Applications`
before enabling Launch at Login from the options menu.

The `Info.plist` template (`AppSkeleton/Info.plist`) and the app icon
(`MiniMonitor.app/Contents/Resources/AppIcon.icns`) are tracked in git
on purpose: they are the app skeleton `build.sh` copies into the staged
bundle. The final bundle's `Info.plist` carries the `MMBuildCommit`
marker, so it — like the binary and code signature — is gitignored
build output and a build never dirties the working tree.

## Notes

- The menu bar shows **icon only** by default (`waveform.path.ecg`).
  Enabling **Detailed Menu Bar** in the options menu (right-click the
  status item) switches to a fixed-width 2-line readout showing
  **CPU, GPU, RAM, Power, Network (↓/↑), and live Disk I/O (R/W)**;
  unavailable readings show `--`, never a fabricated 0. The power
  column is labeled `SYS` or `SOC` after its source (`PWR` when
  unavailable). Live disk I/O is sampled on background ticks only
  while Detailed Menu Bar is active (without polling NVMe SMART);
  right after toggling Detailed on, the Disk column shows `--`
  until the next regular tick samples it, rather than a stale rate.
- The headline power figure is **System power** from AppleSMC (`PSTR`,
  whole-system draw), selected by one shared presentation used by the
  overview and Power detail, so the wattage never switches source
  silently; when SMC is unavailable both fall back to labeled SoC
  package power, and when neither source answers they show
  unavailable (`Power -- W`), never a stale or zero value. Wattage does not determine
  color: the overview/detail Power icon and history chart follow
  Apple's `ProcessInfo.ThermalState` (nominal neutral, fair amber,
  serious/critical red; unavailable secondary neutral), because Apple
  publishes no warning/hot watt thresholds for this machine. The
  SoC breakdown (package + CPU/GPU/ANE/DRAM + Other SoC, the package
  remainder outside the named rails) and adapter power (SMC
  `PDTR`, with `PD0R` as fallback) are shown separately on the Power
  detail page; the adapter reads "Plugged in" only when a positive
  `PDTR`/`PD0R` value proves it, otherwise "Power unavailable" (a
  missing reading says nothing about the plug). A 2026-12-22 probe on
  this Mac16,10 found `PD0R` byte-identical to `PDTR` in every
  idle/load/cooldown sample (ratio 1.000; idle median 3.557 W, load
  median 12.470 W), so the fallback aliases the same rail and may not
  help if their shared source fails. The
  power history chart locks to one labeled source (System preferred),
  pushes a point only on actual power updates (about every 5 s with
  the popover open, 6 s in background, so 60 points span roughly
  5-6 minutes; each point's color is the thermal state when that
  point was sampled, so a past amber/red segment stays amber/red),
  gaps on locked-source failures, and after 3 consecutive
  failed updates relocks to the other source with the old points
  cleared rather than relabeled. On macOS 27 the IOReport Energy Model mJ
  rails stop updating for unentitled readers (CPU/ANE/DRAM freeze at
  0.00 W beside a live GPU rail), so on this M4 the breakdown reads the
  AppleCLPC driver's aggregate energy reports instead (report IDs from
  macmon's CLPC discovery, MIT); frozen or implausible samples show `--`,
  never a confident 0.00 W. A partial IOReport subscription no longer
  blocks the complete fallback source, missing breakdown components
  show `--` individually (package-only readings still show the package
  row), and unknown energy units are rejected instead of guessed.
- The speed test runs `/usr/bin/networkQuality -c` on the default
  interface (no `-I` binding) and labels the result with the JSON
  `interface_name` it actually used, adding an Ethernet/Wi-Fi name only
  on an exact match with a currently connected interface; a missing
  interface shows "interface unknown" rather than a guess. Throughput
  is bits/second converted to Mbps with adaptive precision, so a
  positive value below 0.5 Mbps never displays as 0. The button reads
  **Cancel** while running and **Cancelling…** (disabled) until the
  child has exited, so two tests never overlap; closing the popover or
  sleeping cancels the test, and reopening during exit adopts the
  cancelling run. Stdout/stderr are drained concurrently with bounded
  capture. A 120 s external timeout (a default parallel run normally
  takes roughly 15-20 s; Cancel is available throughout) terminates a
  hung child, escalating to SIGKILL after 5 s. Cancelled, timed-out,
  launch-failed, nonzero/signal-exit, `error_code`/`error_domain`, and
  invalid-output runs each show their own state and keep any previous
  result visible only as "last …", never as the new result. The last
  successful result is retained in memory across popover sessions for
  one hour and labeled once with its age and interface ("just now",
  "2 min ago", …), so
  it cannot be mistaken for a current measurement; it is never written
  to UserDefaults.
- Alerts work with the popover closed. Thermal and memory pressure
  come from the regular 2 s background sample; while Alerts is on,
  one background tick in 15 (~30 s) becomes a full sample so
  network/disk inputs stay fresh, and one in 150 (~5 min) also
  samples disk detail for SMART (the sampler's 60 s SMART throttle
  still applies). With Alerts off, background sampling is exactly
  as before. Turning Alerts on after a previous notification denial
  explains that permission must be allowed in System Settings >
  Notifications first; if permission is later revoked there, the
  toggle turns itself off at the next launch.

- Memory figures are GiB labeled GB, matching Activity Monitor; storage is
  decimal GB, matching Finder. Unavailable readings stay honest:
  unknown memory pressure/thermal state read "Unknown" (never guessed
  "Normal"), an unknown root volume reads "Unknown volume" (never a
  hardcoded name), purgeable space shows "Purgeable N/A" unless both
  capacity readings prove it, and a valid SMART temperature of 0 °C
  displays as 0 °C. If monitor creation fails at launch, the menu bar
  shows N/A and creation retries with backoff instead of fake zeros.
  Network rates use the same honesty as disk I/O: first sample, wake,
  long/short gaps, interface-set changes, and counter resets show
  rate `N/A` with a chart gap and a named reason while session totals
  keep accruing; address-lookup failure is distinguished from "no
  IPv4", and a connected interface without IPv4 says so instead of
  showing a blank address. Chart ceiling labels are prefixed `≤`
  because they are the scale ceiling, not the peak; the memory chart
  carries an explicit `2m` span badge, and each Thermal temperature
  row's middle column reads e.g. `med 41° · now 56°`
  (representative-tier median · raw hotspot peak; the headline is a
  trailing average, named in the `Hotspot avg · P 10s · E/GPU 5s`
  footnote), with fallback/unavailable reasons visible in place.
- Disk I/O identity is per `IOBlockStorageDriver` registry entry: live
  rate and session totals cover all physical non-virtual drives
  (external USB/Thunderbolt included, disk images excluded), baselined
  per driver at launch or first sight. Plug/unplug, counter reset, wake,
  and long page-closed gaps show rate `N/A` with a chart gap instead of a
  fabricated 0 B/s, and unplugging never erases session bytes. The
  Disk page names the proven rate reason (new baseline, drive set
  changed, counter reset, sample too soon/gap too long, drive scan
  failed). SMART is
  filtered to the internal SSD by protocol location, so an external NVMe
  cannot be reported as the internal drive; when SMART is unavailable
  the status names the proven reason (not checked yet, SSD search
  failed, no internal SSD found, multiple internal drives, or SMART
  read failed); status is OK only with no
  critical warning, no media errors, spare at/above threshold, and
  percentage used below 100, and "wear remaining" is exactly
  100 − percentage used, not a general health score.
- Temperatures use a sensor mapping measured on this Mac mini M4 by
  probing all 1369 SMC keys and 40 IOHID temperature services across
  idle/gpu/disk/cpu phases. CPU P/E and GPU cards show the smoothed
  hotspot tier (SMC `Tp`/`Te`/`Tg`) with the representative-tier
  median and current raw peak (shown as `now`) in the row's middle
  column and the averaging window in the section footnote;
  SoC/PMU die is the median of IOHID
  `PMU tdie*` (not a CPU temperature); SSD is the median of NAND + `TH*`.
  Power-gated GPU sentinels and constant/calibration sensors are
  filtered out, and unavailable readings show `--`, never 0. The
  overview CPU temperature is the hotter P/E hotspot, so it
  reads higher than the old SoC-die average. Fan speed is AppleSMC;
  all sensor access is private/read-only with graceful fallback.
- Setup that can fail transiently at login or wake recovers without a
  relaunch: sensor enumeration (IOHID families + SMC keys), the
  IOReport subscription (including expected AppleCLPC channels), SMC
  reopen, and fan discovery retry with bounded backoff (10/20/40/80/
  160 s, capped at 300 s) and promptly after wake, while healthy
  subsystems are not churned. Fan failure never disables SMC
  temperature/power, and a recreated IOReport subscription only
  primes a new baseline, so SoC power stays `--` until a valid delta
  exists instead of showing a spike or stale value. Interface-type
  classifications are cached briefly (authoritative Ethernet/Wi-Fi
  5 minutes; fallback/`Other` 15 s, invalidated on wake), so a
  USB/Thunderbolt Ethernet registered late by SystemConfiguration
  still appears, with Ethernet primary and Wi-Fi shown alongside.
- Overview sections are single VoiceOver buttons
  with current metric values, and are reachable with Full Keyboard
  Access (Tab focus with a keyboard-only focus ring — no ring on
  mouse open/click — Space/Return to activate). The
  menu-bar item announces the expanded CPU/download/upload meaning
  of its compact title, and charts/bars announce labeled values with
  units (percent, B/s rates, W with power source, °C where shown),
  using N/A instead of a stale value when history is empty or a
  reading is unavailable. Increase Contrast strengthens secondary text, borders,
  chart gridlines, and bar tracks; Differentiate Without Color draws
  the secondary series of dual charts dashed with a live-edge marker
  (and names the patterns in the VoiceOver label), while status and
  threshold meaning remains in text/height, not color alone. Both
  settings are honored live while the popover is open. Unavailable
  readings name their reason only where the sampler proves it (disk
  rate/SMART above, too few temperature sensors, address lookup
  failed, Wi-Fi off vs no Ethernet/Wi-Fi); elsewhere the wording stays
  honestly generic (for example "CPU counters unavailable") rather
  than inventing a cause.
- **macOS 26+ Menu Bar visibility:** macOS 26 introduced a privacy toggle
  under **System Settings → Menu Bar** that can hide third-party menu bar
  icons by default. If MiniMonitor is running but its icon does not appear,
  enable MiniMonitor there.
- In the **Network** detail page, clicking an Ethernet or Wi-Fi IPv4
  address (marked with a small copy glyph) copies exactly that
  address to the clipboard; VoiceOver press works too, and "Copied"
  shows only when the pasteboard write provably landed. The address
  is not keyboard-focusable, so hovering it never disturbs window
  focus. Adapter power reads SMC `PDTR` with
  `PD0R` as fallback; on this Mac16,10 the two keys alias the same
  rail (probed byte-identical, 2026-12-22).
- See `REWRITE.md` for architecture notes and `CHANGELOG.md` for history.
