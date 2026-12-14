# MLPerf Runner

A small, native macOS frontend for **MLPerf Client 2.5**. SwiftUI owns the
interface; the official, unmodified client owns downloads, inference, and results.
There is no source or library dependency on MLPerf Client.

## Run on a Mac

Requires **Apple silicon, macOS 14+, and Xcode 16+ command-line tools** to build.

```sh
bash scripts/build-app.sh --open
```

When the runtime is missing, choose **Download MLPerf Client** in the app.
The native installer downloads the official [2.5 CLI release](https://github.com/mlcommons/mlperf_client/releases/tag/v2.5),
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

## Interface

- **Compact header:** the logo, app name, and client version sit above the detected
  hardware card, without a marketing headline or client-installed badge. Runtime
  installation controls appear only when setup is needed.
- **One page, one Mac run:** no sidebar, execution-path picker, model picker, or
  extended-run option. **Run base benchmark** queues every standard Mac MLX
  config with `--prompts base`, using the official configs without modification.
  The button sits at the bottom-right of the Base benchmark card. Run history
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
  show only **View results**; other rows retain **Show files**. Expand **Details & categories**
  for per-category language/agentic metrics, image timings, and recorded run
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

**Run base benchmark** starts immediately, without a confirmation dialog.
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

## Windows scope

The Windows UI is intentionally deferred until the Mac interaction is approved.
The downloader is ready for either official Windows CLI architecture:

```sh
python3 scripts/setup-runtime.py --platform windows-x64
python3 scripts/setup-runtime.py --platform windows-arm64
```

These install separate, ignored runtime directories and do not implement a
Windows frontend. The intended Windows UX has two top-level paths: WindowsML
(platform) and device-matched IHV optimized, backed by runtime device enumeration.
No Windows compatibility is claimed by this Mac prototype.
The Windows metrics panel should show **NPU activity** in place of **ANE
activity**, with the same grayed-out state when the OS or driver does not
provide a supported utilization counter.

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

The application icon is the unmodified
[upstream MLPerf macOS icon](https://github.com/mlcommons/mlperf_client/blob/d728dde01c4d15307513e74244191eb4d2d302b0/src/gui/resources/AppIcon.icns),
used for the app bundle, Dock, compact header, and About window. Its source attribution and upstream
Apache 2.0 license are in `Sources/MLPerfRunner/Resources/`.
The Dock rendering adds transparent padding around the full-bleed artwork to
match native Mac icon sizing; the source asset is unchanged.
