---
name: playcover-ctl
description: Capture zero-TCC screenshots and MP4 videos, inspect live in-process Metal/memory/CPU telemetry, capture frame-boundary .gputrace bundles, and record/summarize xctrace Instruments traces for iOS apps running on Mac via PlayCover (`playcover-ctl` CLI). Use when inspecting, capturing, benchmarking, or diagnosing rendering or performance of a PlayCover iOS app on Apple Silicon Mac.
---

# PlayCover Agent CLI (`playcover-ctl`)

`playcover-ctl` drives the in-process `PlayTools` Agent server (`127.0.0.1` loopback HTTP) and macOS host profilers without requiring macOS Screen Recording (TCC) permissions—screenshots and Metal recordings remain clean even when the game window is occluded or behind other windows.

CLI location: `playcover-ctl` (installed to `~/bin/playcover-ctl`, symlinked into `PlayCover.app/Contents/MacOS/playcover-ctl`). Every command outputs structured JSON on stdout (and diagnostics to stderr).

---

## 1. Session Discovery

```bash
# List running PlayCover apps with active PlayTools Agent sessions
playcover-ctl list [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>]
```

- When multiple PlayCover apps or sandbox instances are running, pass `--bundle-id <id>`, `--sandbox <name>|default`, or `--pid <pid>` to disambiguate (`--sandbox default` matches the unsandboxed primary instance).
- Session registrations live in `~/Library/Containers/io.playcover.PlayCover/Agent/sessions/<pid>.json` and stale dead PIDs are pruned automatically.

---

## 2. Zero-TCC Screenshots & MP4 Recording

```bash
# Single PNG screenshot (auto prefers zero-copy Metal hook, falls back to UIKit)
playcover-ctl screenshot [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [-o /tmp/frame.png] [--source auto|metal|uikit]

# Fixed-duration H.264 MP4 recording (1..60 fps)
playcover-ctl record --duration 3 [--fps 30] [--bundle-id <id>] [--sandbox <name>|default] [-o /tmp/clip.mp4]

# Async start / status / stop recording
playcover-ctl record start [--fps 30] [--max-duration 300] [--bundle-id <id>] [--sandbox <name>|default] [-o /tmp/clip.mp4]
playcover-ctl record status [--bundle-id <id>] [--sandbox <name>|default]
playcover-ctl record stop [--bundle-id <id>] [--sandbox <name>|default] [-o /tmp/clip.mp4]
```

Notes:
- `--source auto` hooks `CAMetalLayer` / `MTLCommandBuffer` in-process (works even when the host window is occluded, unlike `screencapture`).
- `PlayTools` converts linear HDR swapchains lazily via an inline Metal compute kernel without `CIContext` to avoid `0xDEAD10CC` background termination.

---

## 3. In-Process & Host Performance Telemetry (`perf`)

```bash
# Combined Metal render/GPU/FPS + vmmap footprint snapshot (optionally reset and sample N seconds)
playcover-ctl perf [snapshot] [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--window <sec>] [--reset]

# Reset the 300-frame rolling window & hitch counters before a benchmark run
playcover-ctl perf reset [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>]

# Memory breakdown from vmmap -summary (plus optional leaks --nostacks --groupByType)
playcover-ctl perf mem [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--leaks] [--top 15]

# CPU call-stack sampling via /usr/bin/sample (surfaces non-idle active hotspots)
playcover-ctl perf cpu [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--duration 3] [--top 15]

# Runtime uncached shader compilation counts from Metal HUD system log
playcover-ctl perf shaders [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--last 2m]
```

What `perf snapshot` reports:
- `fps` & `frameTimeMs` (`avg`, `min`, `p50`, `p95`, `p99`, `max`) and `hitches` (`over33ms`, `over50ms`, `over100ms`, `hitchRatePercent`).
- `gpuTimeMs` (`MTLCommandBuffer.GPUStartTime`/`GPUEndTime`, accumulated across command buffers per frame).
- `rendering.latest` & `rendering.avgPerFrame`: `drawCalls`, `indexedDrawCalls`, `indirectDrawCalls`, `triangles`, `renderPasses`, `emptyRenderPasses`, `computePasses`, `computeDispatches`, `psoSwitches`, `redundantPsoSwitches`, `commandBuffers`.
- `device`: `currentAllocatedBytes`, `currentAllocatedMB`, `recommendedMaxWorkingSetMB`.
- `process` & `hostMemory`: Mach `phys_footprint` / CPU% plus `vmmap` `IOAccelerator` and `IOSurface` GPU memory breakdown.

---

## 4. Frame-Boundary `.gputrace` Capture (`gputrace`)

Because Apple's Metal Capture Layer (`MTL_CAPTURE_ENABLED=1`) must be enabled **before the first `MTLCreateSystemDefaultDevice()` call**, default app launches keep zero capture overhead (`supported: false`). Use `gputrace launch` or persisted `enable`/`disable` flags:

```bash
# Check whether capture layer is active in the running process
playcover-ctl gputrace status [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>]

# Relaunch app with MTL_CAPTURE_ENABLED=1 (add --hud-log for Metal HUD shader compile logging)
playcover-ctl gputrace launch --bundle-id <id> [--sandbox <name>|default] [--relaunch] [--hud-log] [--timeout 15]

# Or persist flag in ~/Library/Containers/io.playcover.PlayCover/Agent/flags/<bundleId>.json for normal (non-sandboxed) launches
playcover-ctl gputrace enable --bundle-id <id> [--hud-log]
playcover-ctl gputrace disable --bundle-id <id>

# Capture 1..5 clean frame(s) on exact primary present boundaries
playcover-ctl gputrace [capture] [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [--frames 1] [--timeout 10] [-o /tmp/frame.gputrace] [--open]

# Offline inspect an existing .gputrace bundle (metadata, file counts, topFiles, shader/pass labelHints)
playcover-ctl gputrace inspect /tmp/frame.gputrace [--top 25]
```

Disable or omit the capture flag during normal play or FPS microbenchmarking so Metal's capture layer (`CaptureMTLDevice`) is not loaded.

---

## 5. Deep Instruments Traces (`trace` via `xcrun xctrace`)

`playcover-ctl trace` records `--instrument`-based traces (avoiding Xcode 26+ `--template` export issues) and deterministically parses `xctrace export` XML + `xctrace triage` into compact JSON:

```bash
# Record and immediately summarize a trace (profiles: gpu, cpu, memory, full)
playcover-ctl trace [record] --profile gpu [--duration 5] [--bundle-id <id>] [--sandbox <name>|default] [--pid <pid>] [-o /tmp/gpu.trace] [--top 15] [--open]
playcover-ctl trace record --profile cpu --duration 5
playcover-ctl trace record --profile memory --duration 5
playcover-ctl trace record --profile full --duration 5

# Offline summarize any existing .trace file
playcover-ctl trace inspect /tmp/gpu.trace [--top 15]
```

Profile mapping:
- `gpu` (default): `GPU` + `Metal Application` + `Hitches` (extracts per-PID `metal-gpu-intervals` and `metal-application-intervals` primary execution durations)
- `cpu`: `Time Profiler` + `Hitches` + `Hangs` (outputs `topLeafFunctions`, non-idle `topActiveLeafFunctions`, `topInclusiveFunctions`, `topThreads`, and `hangsTriage`)
- `memory`: `Virtual Memory Trace` + `Activity Monitor` (no root/SIP prompt on attach; summarizes VM faults and live RSS/CPU)
- `full`: `Time Profiler` + `GPU` + `Metal Application` + `Hitches` + `Hangs` + `os_signpost`

---

## 6. Multi-Instance Isolated Sandboxes (`sandbox`)

Run multiple concurrent, OS-sandbox-isolated instances of the same game (APFS CoW clones with distinct `CFBundleIdentifier` `<bundleId>.pcprofile.<name>`, separate macOS containers/UserDefaults/caches/WebKit/Metal shader caches, separate `PlayChain.db`, and distinct IDFV):

```bash
# Launch (create or auto-sync APFS clone if base .app updated) an isolated sandbox instance
playcover-ctl sandbox launch --bundle-id <id> --sandbox <name> [--app <path>] [--relaunch] [--spoof-bundle-id|--no-spoof-bundle-id] [--gputrace|--no-gputrace] [--hud-log] [--timeout 15]

# List / inspect sandboxes and live status
playcover-ctl sandbox list [--bundle-id <id>]
playcover-ctl sandbox status --bundle-id <id> --sandbox <name>

# Stop, reset saves/PlayChain, or permanently delete a sandbox
playcover-ctl sandbox stop --bundle-id <id> --sandbox <name>
playcover-ctl sandbox reset --bundle-id <id> --sandbox <name> [--new-device-id] [--force]
playcover-ctl sandbox delete --bundle-id <id> --sandbox <name> [--force]

# Target any runtime command at a specific sandbox instance
playcover-ctl screenshot --bundle-id <id> --sandbox <name> -o /tmp/frame.png
playcover-ctl perf snapshot --bundle-id <id> --sandbox <name>
```

Notes:
- `--spoof-bundle-id` is off by default; enable it only when the game or third-party SDK enforces the original bundle ID (Apple system frameworks continue seeing the real clone bundle ID to prevent container crossover).
- Sandbox names are lowercased (`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`, `default` reserved). Each running sandbox holds `<sandboxRoot>/.sandbox.lock` via `flock(2)`.

---

## Troubleshooting & Apple Silicon Caveats

- **Apple Silicon vs physical iPhone**: Draw calls, render/compute passes, redundant PSO switches, triangle counts, shader logic, memory leaks, and uncached shader compiles transfer faithfully from iOS. Absolute GPU ms, tile-memory spill headroom, register pressure, and thermal throttling cannot replace physical iPhone A-series verification.
- **`no_running_app`**: Launch the app under PlayCover (ensure PlayTools is injected) and re-check `playcover-ctl list`.
- **`gputrace_not_enabled` / `already_running_without_gputrace`**: Run `playcover-ctl gputrace launch --bundle-id <id> --relaunch` (or `gputrace enable` and restart the app).
- **`perf shaders` returns 0**: Relaunch with `--hud-log` (`MTL_HUD_LOG_ENABLED=1` & `MTL_HUD_LOG_SHADER_ENABLED=1`) before first Metal device creation.
