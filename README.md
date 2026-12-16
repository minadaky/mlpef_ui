# MLPerf Runner

A small, native macOS and Windows frontend for **MLPerf Client 2.5**. SwiftUI
and WPF own their respective interfaces; the official, unmodified client owns
inference and results. There is no source or library dependency on MLPerf Client.

![MLPerf Runner on macOS, showing the platform benchmark and live system utilization.](docs/images/mlperf-runner-macos.png)

![MLPerf Runner on Windows, showing the WindowsML and IHV benchmark paths and live system utilization.](docs/images/mlperf-runner-windows.png)

## Run on a Mac

Requires **Apple silicon, macOS 14+, and Xcode 16+ command-line tools** to build.

```sh
bash scripts/build-app.sh --open
```

When the runtime is missing, the app automatically downloads it at launch, without
a setup screen or confirmation. Progress, errors, cancellation, and retry are shown
in the bottom status bar. The native installer downloads the official [2.5 CLI release](https://github.com/mlcommons/mlperf_client/releases/tag/v2.5),
verifies its pinned SHA-256, and installs it under
`~/Library/Application Support/MLPerf Runner/Runtime/2.5/macos/`, shared across builds
and worktrees. It also downloads the full upstream config catalog from a pinned source revision,
verifying each Git blob. The executable, licenses, and runnable configs come from
the release ZIP, not the source catalog. **No runtime, config downloads, or model
weights are checked in.** Installation shows phase/catalog progress, supports cancellation and retry, and stages
downloads before publishing; an incomplete installation is never presented as ready.
A shared install lock prevents simultaneous installers from racing. It refuses to
overwrite an existing installation; choose **Reload**, or move that exact platform
directory aside if it is damaged. Viewing saved results does not require a runtime.
Release URLs, checksums, and the catalog revision live in the bundled
`Sources/MLPerfRunner/Resources/runtime.json`; no floating “latest” release is used.

The app is built at `.build/MLPerf Runner.app` and ad-hoc signed for local use.
For development, `swift run MLPerfRunner` also works from the repository root.
Set `MLPERF_RUNTIME_DIR` when launching the executable directly to use a different
installation directory; the app does not install into an override path. Existing
checkout-local installations are unchanged and can be used through this override.
The optional `python3 scripts/setup-runtime.py --platform macos` command uses the
same manifest and shared destination; Python 3 is needed only for that script.

## Mac interface

- **Compact header:** the logo, app name, and client version sit above the detected
  hardware card, without a marketing headline or client-installed badge. Runtime
  installation runs automatically when needed, with progress in the status bar.
- **One page, one Mac run:** no sidebar, execution-path picker, model picker, or
  extended-run option. **Run platform benchmark** queues every standard Mac MLX
  config with `--prompts base`, using the official configs without modification.
  The button sits at the bottom-right of the Platform benchmark card. Run history
  comes before Advanced; the compact footer shows live status on the left and
  grey run context on the right.
  Models and workloads are listed before running:

  | Model | Workloads |
  | --- | --- |
  | Qwen 3 8B | Language generation and agentic |
  | Phi 4 Mini | Language generation |
  | FLUX.2 Klein 4B | Image generation |

- **Advanced disclosure:** search the complete catalog, filter by workload and
  category, and toggle hardware matching. Each config is marked as included in
  the base run or not. **Run config** runs one original hardware-matching config
  included in the installed release, after download/resource-use confirmation.
  Individual runs use base prompts, the shared cache, and their own history/result
  folders; they do not change the base suite. Catalog-only configs cannot run.
  Alternate backends, extended configs, experimental configs, and other platforms
  are not part of the base run. **Show config** reveals the original JSON in Finder.
  The raw **Activity & command** log is also here, collapsed by default.
  Disclosure headers are clickable as well as their arrows, including Run history
  and result details; their appearance is unchanged.
- **Hardware detection:** CPU, Apple-silicon architecture (including Rosetta),
  physical memory, macOS version, and Metal GPU are queried locally. A hardware
  match is deliberately not a promise of sufficient model memory or provider
  support. Intel Macs cannot run this official arm64 runtime.
- **Check device (under Advanced):** optional troubleshooting, not a required step
  before a benchmark. Explicitly invokes `--enumerate-devices` for each base config, which can download
  provider dependencies but not model weights. Only a successful exit plus a
  supported device listing is treated as verified; empty/failed checks remain
  inconclusive. Verification is per config and resets when the app restarts.
- **Real runs:** runs the four base configs sequentially with a shared cache,
  isolated result directories, live stdout/stderr, and cancellation. A failure
  stops the queue rather than presenting a partial run as successful.   The entire
  suite is one history entry; an individual config is its own named entry.
  History is a disclosure on the same page. Use
  **Show files** to inspect MLPerf's own result files. Cancellation escalates to
  the client's private process group if its subprocesses keep running. A damaged
  history entry is reported without hiding other readable runs.
- **Completed results:** **View results** in Run history opens a sheet with each
  model/workload's original MLPerf metrics and units. Completed benchmark rows
  show only **View results**; other rows retain **Show files**. Agentic workloads
  with no overall result show their category metrics directly. Expand **Details & categories**
  for additional category metrics, image timings, and recorded run
  context. Compact cards show benchmark success; positive result verification
  appears only in details, without an unverified label. No combined score is
  invented. Missing or unreadable `config-N/results.json` files
  are reported per config without hiding the other results. Click a result file
  path to reveal its original JSON in Finder; its full path is shown on hover.
  Viewing results makes no downloads or changes to the files.
- **History actions:** **Show files** and **View results** have matching widths and
  fonts. **Delete** asks for confirmation, then permanently removes that run's
  directory and history row. Active runs cannot be deleted; cached models and the
  installed runtime are untouched. Per-run locks also protect active runs from
  recovery or deletion by another window/app. A deletion failure leaves the row visible and
  reports an error.
- **Curated footer:** overlays the full bottom edge of the window. The page
  scrolls far enough to reveal its last controls above the footer, even when
  System utilization is expanded. Shows download/file counts, unpacking,
  verification, model preparation, inference calls, and agentic tool execution.
  The UI reads per-config executor logs because inference events are not emitted
  to stdout. Counts include warmup/repeat inference calls; the CLI does not expose
  a reliable selected-run prompt total, so validation-reference counts are never
  presented as a prompt total. File progress is not a byte-based estimate for the
  entire download. Progress spans the window's bottom edge and pulses gently
  while a run is active without a known file fraction. Full command
  output remains under **Advanced**.
- **System utilization:** the footer chevron can open the panel even while idle.
  Starting a benchmark opens it automatically; device checks do not. It samples
  system-wide CPU busy, estimated available RAM (free plus inactive memory),
  GPU activity, and power source about once a second only while the panel is
  open, even during a benchmark. Dials show CPU busy, RAM used (total minus
  estimated available RAM), and GPU activity; GPU activity is the highest
  device utilization reported by a GPU driver. Missing counters, including ANE,
  show a muted dial rather than 0%. No elevated privileges, polling subprocesses,
  or per-run telemetry files are used. On Macs with a battery, the power dial
  shows its charge even on AC. Elapsed time appears in the footer during a run
  and keeps updating with the utilization panel collapsed.

The CLI downloads only the assets required by the config currently being run:
model files, tokenizers, selected prompts, verification data, and execution-provider
dependencies. Browsing the catalog downloads no model weights. Normal download
behavior reuses cached files; adding models to a suite naturally adds their required
downloads. A config-provided archive can contain multiple files.

**Run platform benchmark** starts immediately, without a confirmation dialog.
Individual config runs still ask for confirmation. Benchmarks can require multi-GB
downloads and substantial resources. Review the upstream licenses with **View licenses**
in **Help → About MLPerf Runner** (also available from the standard app menu).
Closing the last window quits the app, stopping any active run or installation
before it exits.
The license button is not part of the main benchmark interface.
The interface does not accept licenses on your behalf. Agentic configurations
can execute generated Python via upstream tools; use only in a suitable environment.
The UI does not upload results; the client downloads its own dependencies.

Writable data lives outside both the source tree and runtime:

```text
~/Library/Application Support/MLPerf Runner/
  Runtime/2.5/macos/       # verified client, licenses, and configuration catalog
  Cache/                   # client-managed models and execution providers
  Runs/Platform Base - 2026-12-14_13-54-13.171/
    run.json               # frontend run metadata
    console.log            # full suite log, with config/command boundaries
    config-1/              # first config's log and original client results
    config-2/              # second config's log and original client results
    ...
```

New run folders use a purpose label followed by local date/time in
`yyyy-MM-dd_HH-mm-ss.SSS` order, so names group by purpose and sort chronologically
within each group. Device checks use `Platform Base Device Check`. A numeric
suffix prevents overwriting if timestamps collide. Existing UUID-named runs
remain unchanged and continue to appear in history.
Individual config benchmarks use the full config name without `.json`, flattening
its path separators to ` - ` so workload, model, and provider remain distinguishable:
`llm - qwen3 - macOS_llamacpp-Metal_GPU - 2026-12-14_15-41-36.007`.
Existing run directories are not renamed.

## Run on Windows

The Windows frontend is **one `MLPerfRunner.exe`** for x64 and ARM64. It targets
the .NET Framework 4.8 included even in the original Windows 11 release. There
are no companion files, app frameworks to install, or elevated permissions needed
for the UI: no .NET SDK, modern .NET Desktop Runtime, or separate Visual C++
Redistributable is needed to launch the frontend. The official MLPerf Client still requires supported hardware and
drivers, disk space, and the [Visual C++ Redistributable listed by MLCommons](https://mlcommons.org/benchmarks/client/#minimum-system-requirements).

To build the EXE from source, use the .NET 10 SDK from the repository root in
PowerShell. The SDK and framework reference assemblies are build-time only:

```powershell
dotnet build .\Windows\MLPerfRunner\MLPerfRunner.csproj -c Release
.\Windows\MLPerfRunner\bin\Release\net48\MLPerfRunner.exe
```

For distribution, copy only `MLPerfRunner.exe` from that directory.

When the shared runtime is missing, Windows automatically downloads the pinned
release for the OS's native architecture and the verified config catalog on
launch. The download can be cancelled or retried; an existing runtime is never
replaced automatically. Like the Mac, setup uses only the status bar: download
progress, verification, installation errors, and Cancel/Retry/Reload controls
appear there, with no missing-client card on the page. Runtime, shared cache, and run history live under
`%LOCALAPPDATA%\MLPerf Runner`. Set `MLPERF_RUNTIME_DIR`
before launching to use an existing installation of the same version and
architecture. The app does not install into an override.

The Windows app uses the Mac's compact header, hardware card, and benchmark
card layout, followed by Run history and Advanced. The two benchmark cards
sit side by side:

| Path | What runs |
| --- | --- |
| **Platform benchmark** | Uses only official **WindowsML** configs, across the vendors and devices supported by the installed release. |
| **IHV optimized path** | Uses vendor-specific configs such as CUDA, OpenVINO, Ryzen AI, or QNN. It automatically picks one verified device and config per workload. |

Both use base prompts and the same cache, and run sequentially. Automatic runs
probe configs that match detected hardware or were previously verified by the
client. The official CLI checks support again before picking a config. The app prioritizes
verified GPUs with at least 2 GiB of dedicated VRAM, then hybrid NPU/GPU configs,
NPUs, other GPUs, and NPU/CPU hybrids. Windows' DXGI high-performance adapter order
breaks GPU ties; verified NVFP4 variants are preferred on recognized Blackwell GPUs.
This is a hardware-based performance preference, not a measured ranking or a
guarantee that a model fits in memory. The chosen config and any pinned device
are recorded with the results. Providers that don't accept a device ID choose
their own device. Each workload names the vendor of each participating CPU,
GPU, or NPU, plus the API stack, such as **WinML / TensorRT RTX** or
**llama.cpp / CUDA**. Hybrid workloads identify the chips separately: a
configuration's vendor does not set the CPU brand. Hardware is a preview until
the client verifies support; the cards then show the selection from the latest check.

WindowsML does not fall back to a vendor backend, and the IHV path does not fall
back to WindowsML. The official release doesn't provide every workload on every
device. A run records unpackaged or unsupported workloads as unavailable and
runs the rest; it fails explicitly if there are no verified configs. An inference
failure stops the remaining queue. If WindowsML reports a catalog acquisition
error, check the provider diagnostics in **Activity & command** and see
[Microsoft's WindowsML troubleshooting guide](https://learn.microsoft.com/en-us/windows/ai/new-windows-ml/execution-provider-errors).
Device checks can download provider dependencies
but not model weights; benchmark runs can download multiple GB. Review the
licenses in the installed runtime's `EULA` folder before running. Agentic
workloads can execute generated Python.

**Advanced** has a searchable catalog with **Show config** and **Run config**
on each runnable row. **Run config** starts immediately with base prompts;
catalog-only rows can be viewed but not run. **Matching this PC** requires the
accelerators in the config, from the right vendor, or a successful device check.
Turn it off to browse nonmatching configs. The optional **Check device** can
probe all packaged suite configs, including ones missed by Windows detection.
The raw Activity & command log stays in Advanced. The footer shows progress
and elapsed time. Expand **System utilization** for the Mac-style compact circular
dials: CPU busy, RAM used (with available GiB beneath), GPU and NPU activity,
and battery charge with a power-source badge. PCs without a battery show a power
icon instead. Unavailable counters use muted dashed dials rather than zero;
a genuine zero remains a measured value. Elapsed time stays in the footer even
with the panel expanded. **Run history** and **Advanced** start collapsed on first
launch; their last expanded/collapsed states are saved in
`%LOCALAPPDATA%\MLPerf Runner\ui-state.json` and restored on the next launch.
Run history still opens when a benchmark produces results. **View results** uses the
same layout as the Mac, with visible summary metrics (or agentic category
metrics when no overall result is reported), a file link per card, and optional
run details. Deleting a run leaves the cache and runtime alone.

Run the Windows frontend tests without downloading models:

```powershell
dotnet run --project .\Windows\MLPerfRunner.Tests\MLPerfRunner.Tests.csproj
```

## Development

```sh
swift test
bash scripts/build-app.sh
```

For an integration check against the downloaded runtime (device enumeration only,
no model inference):

```sh
MLPERF_TEST_RUNTIME_DIR="$HOME/Library/Application Support/MLPerf Runner/Runtime/2.5/macos" swift test
```

The Swift package has no third-party dependencies. Tests cover config
classification, hardware exclusions, exact CLI arguments, device-check parsing,
process output, launch failure, suite sequencing, curated progress and log
tailing, failure/cancellation stopping the queue, and persisted run history. The
optional integration check may download provider dependencies. A full benchmark
requires large model downloads and is intentionally not run by setup, build, or tests.

This is an independent prototype, not an official MLCommons application or a
claim of submission-compliant results.

The Mac application icon is the unmodified
[upstream MLPerf macOS icon](https://github.com/mlcommons/mlperf_client/blob/d728dde01c4d15307513e74244191eb4d2d302b0/src/gui/resources/AppIcon.icns),
used for the app bundle, Dock, compact header, and About window. Its source attribution and upstream
Apache 2.0 license are in `Sources/MLPerfRunner/Resources/`.
The header and About artwork is cached; missing or unreadable artwork is logged
and uses the application icon instead of terminating the app.
The Dock rendering adds transparent padding around the full-bleed artwork to
match native Mac icon sizing; the source asset is unchanged. Windows embeds the
[upstream Windows icon](https://github.com/mlcommons/mlperf_client/blob/d728dde01c4d15307513e74244191eb4d2d302b0/src/gui/resources/AppIcon.ico)
in the EXE for the taskbar, window, and header.
