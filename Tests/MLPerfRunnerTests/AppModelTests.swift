import AppKit
import BenchmarkCore
import Foundation
import IOKit.ps
import Testing
@testable import MLPerfRunner

@Test @MainActor
func brandingLoadsBundledIconAndCachesIt() throws {
    let url = try #require(Bundle.module.url(forResource: "AppIcon", withExtension: "icns"))
    let expected = try #require(NSImage(contentsOf: url))
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let image = Branding.loadIcon(from: [missing, url])
    #expect(image.tiffRepresentation == expected.tiffRepresentation)
    #expect(Branding.icon === Branding.icon)
}

@Test @MainActor
func brandingFallsBackForMissingOrUnreadableArtwork() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).icns")
    try Data("invalid icon".utf8).write(to: url)
    defer {
        do { try FileManager.default.removeItem(at: url) }
        catch { Issue.record(error) }
    }
    #expect(Branding.loadIcon(from: []).isValid)
    #expect(Branding.loadIcon(from: [url]).isValid)
}

@Test @MainActor
func defaultRuntimeUsesSharedStorageAndBundledPinnedManifest() throws {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfShared-\(UUID().uuidString)")
    let model = AppModel(storage: storage)
    try #require(ProcessInfo.processInfo.environment["MLPERF_RUNTIME_DIR"] == nil)
    #expect(model.root == storage.appendingPathComponent("Runtime/2.5/macos", isDirectory: true))
    #expect(model.usesSharedRuntime)
    #expect(model.runtimeManifest?.version == "2.5")
    #expect(model.runtimeManifest?.assets["macos"]?.url.host == "github.com")
    #expect(model.canInstall == (model.hardware.architecture == "arm64"))
    #expect(model.records.isEmpty)
    #expect(model.setupError != nil)
}

@Test(.enabled(if: Hardware.detect().architecture == "arm64")) @MainActor
func launchStartsMissingRuntimeInstallationOnlyOnce() async throws {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfAutoInstall-\(UUID().uuidString)")
    let root = RuntimeInstaller.sharedDirectory(storage: storage, version: "2.5")
    let model = AppModel(root: root, storage: storage)
    model.prepareRuntime()
    #expect(model.isInstalling)
    #expect(!model.canRun)
    #expect(!model.canCheck)
    model.prepareRuntime()
    model.cancelInstallation()
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while model.isInstalling && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!model.isInstalling)
    #expect(model.installationError == nil)
    #expect(model.installationMessage.contains("cancelled"))
    #expect(!FileManager.default.fileExists(atPath: root.path))
    model.prepareRuntime()
    #expect(!model.isInstalling)
    #expect(model.canInstall)
}

@Test(arguments: [false, true]) @MainActor
func launchDoesNotReplaceExistingRuntime(ready: Bool) throws {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfExistingRuntime-\(UUID().uuidString)")
    let root = RuntimeInstaller.sharedDirectory(storage: storage, version: "2.5")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
        do { try FileManager.default.removeItem(at: storage) }
        catch { Issue.record(error) }
    }
    if ready { try fakeRuntime(at: root) }
    let model = AppModel(root: root, storage: storage)
    #expect((model.setupError == nil) == ready)
    model.prepareRuntime()
    #expect(!model.isInstalling)
    #expect(!model.canInstall)
}

@Test @MainActor
func launchDoesNotInstallIntoCustomRuntimePath() {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfCustomRuntime-\(UUID().uuidString)")
    let model = AppModel(root: storage.appendingPathComponent("custom-runtime"), storage: storage)
    model.prepareRuntime()
    #expect(model.setupError != nil)
    #expect(!model.isInstalling)
    #expect(!model.canInstall)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MLPERF_TEST_RUNTIME_DIR"] != nil))
@MainActor
func realDeviceCheckPersistsOutputAndRestoresHistory() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["MLPERF_TEST_RUNTIME_DIR"])
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfRunnerTests-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: storage) }
        catch { Issue.record(error) }
    }
    let root = URL(fileURLWithPath: path)
    let model = AppModel(root: root, storage: storage)
    #expect(model.setupError == nil)
    #expect(model.runConfigs.count == 4)
    #expect(model.canCheck)
    model.start(.enumerate)
    let deadline = Date().addingTimeInterval(60)
    while model.isRunning && Date() < deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    if model.isRunning {
        model.stop()
        Issue.record("Device check exceeded 60 seconds")
        while model.isRunning { try await Task.sleep(for: .milliseconds(50)) }
    }
    #expect(model.error == nil)
    #expect(model.status == "Devices verified")
    #expect(model.runConfigs.allSatisfy { model.probes[$0.id] == .supported })
    let record = try #require(model.records.first)
    let log = try String(contentsOf: record.directory.appendingPathComponent("console.log"), encoding: .utf8)
    #expect(log.contains("Device ID:"))
    #expect(record.exitCode == 0)
    let restored = AppModel(root: root, storage: storage)
    #expect(restored.records.count == 1)
    #expect(restored.records.first?.status == "Devices verified")
    #expect(restored.probes.isEmpty)
    // Enumeration must not fetch the multi-gigabyte model weights.
    let cache = storage.appendingPathComponent("Cache")
    let enumerator = try #require(FileManager.default.enumerator(at: cache, includingPropertiesForKeys: [.fileSizeKey]))
    var bytes = 0
    for file in enumerator.allObjects.compactMap({ $0 as? URL }) {
        bytes += try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        #expect(!file.lastPathComponent.contains("safetensors"))
    }
    #expect(bytes < 200_000_000)
}

private func fakeRuntime(
    at root: URL, failingConfig: Int? = nil, slow: Bool = false, executorProgress: Bool = false,
    additionalConfig: String? = nil
) throws {
    var paths = [
        "agentic/qwen3/macOS_MLX_GPU.json",
        "image-gen/flux2klein/macOS_MLX_GPU.json",
        "llm/phi4mini/macOS_MLX_GPU.json",
        "llm/qwen3/macOS_MLX_GPU.json"
    ]
    if let additionalConfig { paths.append(additionalConfig) }
    for path in paths {
        let data = Data("""
        {"SystemConfig":{"Comment":"Fixture"},"Scenarios":[
        {"Name":"qwen3","Models":[{"ModelName":"Qwen3"}],"ExecutionProviders":[{"Name":"\(path.contains("llamacpp") ? "llama.cpp" : "MLX")"}]}]}
        """.utf8)
        for prefix in ["", "catalog/"] {
            let url = root.appendingPathComponent(prefix + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }
    try JSONSerialization.data(withJSONObject: [
        "version": "2.5", "platform": "macos", "catalogRevision": "fixture",
        "packagedConfigs": paths
    ]).write(to: root.appendingPathComponent("installation.json"))
    let executable = root.appendingPathComponent("mlperf-mac")
    try Data("""
    #!/bin/sh
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --config) config="$2"; shift 2 ;;
        --output-dir) output="$2"; shift 2 ;;
        --prompts) prompts="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s\\n%s\\n' "$config" "$prompts" > "$output/invocation.txt"
    echo RUN_STARTED
    echo 'Downloading necessary files...'
    echo 'Download safetensors.zip (Task 3/51) finished in 00:02:40.000 seconds'
    \(executorProgress ? "/bin/sleep 1\necho '[12-14-2026 13:20:38.067] qwen3 INFO  - power_begin' > \"$output/qwen3_executor.log\"" : "")
    \(slow ? "exec /bin/sleep 30" : "")
    \(failingConfig.map { "case \"$output\" in */config-\($0)) exit 7 ;; esac" } ?? "")
    echo 'Device ID: 0, Device Name: Test GPU'
    """.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    try #require(FileManager.default.isExecutableFile(atPath: executable.path))
}

@MainActor
private func waitForCompletion(_ model: AppModel) async throws {
    let deadline = Date().addingTimeInterval(15)
    while model.isRunning && Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    if model.isRunning {
        model.stop()
        Issue.record("Suite did not complete before timeout")
        while model.isRunning { try await Task.sleep(for: .milliseconds(20)) }
    }
}

@Test @MainActor
func baseRunExecutesAllConfigsWithBasePromptsAndIsOneHistoryEntry() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfSuite-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let root = directory.appendingPathComponent("runtime")
    try fakeRuntime(at: root)
    let model = AppModel(root: root, storage: directory.appendingPathComponent("storage"))
    try #require(model.canRun, "Setup: \(model.setupError ?? "ready"); configs: \(model.configs.count); chip: \(model.hardware.architecture); GPU: \(model.hardware.gpu ?? "none")")
    model.start(.benchmark)
    try await waitForCompletion(model)
    #expect(model.status == "Completed")
    #expect(model.runStartedAt == nil)
    #expect(model.error == nil)
    #expect(model.records.count == 1)
    let record = try #require(model.records.first)
    #expect(record.configID.components(separatedBy: "\n") == model.runConfigs.map(\.id))
    #expect(record.directory.lastPathComponent.hasPrefix("Platform Base - "))
    let restored = AppModel(root: root, storage: directory.appendingPathComponent("storage"))
    #expect(restored.records.first?.directory == record.directory)
    for (index, config) in model.runConfigs.enumerated() {
        let output = record.directory.appendingPathComponent("config-\(index + 1)")
        let invocation = try String(contentsOf: output.appendingPathComponent("invocation.txt"), encoding: .utf8)
        #expect(invocation == "\(root.appendingPathComponent(config.id).path)\nbase\n")
    }
}

@Test @MainActor
func individualReleaseConfigRunsAloneAndPersistsNamedHistory() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfConfig-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let root = directory.appendingPathComponent("runtime")
    let configID = "llm/qwen3/macOS_llamacpp-Metal_GPU.json"
    try fakeRuntime(at: root, additionalConfig: configID)
    let storage = directory.appendingPathComponent("storage")
    let model = AppModel(root: root, storage: storage)
    let config = try #require(model.configs.first { $0.id == configID })
    try #require(model.canRun(config))
    #expect(model.runConfigs.count == 4)
    #expect(!model.runConfigs.contains { $0.id == configID })
    model.start(.benchmark, config: config)
    #expect(!model.canRun(config))
    try await waitForCompletion(model)
    #expect(model.error == nil)
    #expect(model.status == "Completed")
    let record = try #require(model.records.first)
    #expect(model.records.count == 1)
    #expect(record.configID == configID)
    #expect(record.title == "Qwen 3 8B · Language · llama.cpp")
    #expect(record.directory.lastPathComponent.hasPrefix("llm - qwen3 - macOS_llamacpp-Metal_GPU - "))
    let invocation = try String(contentsOf: record.directory.appendingPathComponent("config-1/invocation.txt"), encoding: .utf8)
    #expect(invocation == "\(root.appendingPathComponent(configID).path)\nbase\n")
    #expect(!FileManager.default.fileExists(atPath: record.directory.appendingPathComponent("config-2").path))
    let restored = AppModel(root: root, storage: storage)
    #expect(restored.records.first?.title == record.title)
    #expect(restored.records.first?.configID == configID)
    #expect(restored.runConfigs.count == 4)
}

@Test @MainActor
func individualRunsRejectCatalogOnlyUnknownAndUnsupportedConfigs() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfConfigGuard-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let root = directory.appendingPathComponent("runtime")
    try fakeRuntime(at: root)
    let configID = "llm/catalog-only/macOS_MLX_GPU.json"
    let source = root.appendingPathComponent("llm/qwen3/macOS_MLX_GPU.json")
    let catalogFile = root.appendingPathComponent("catalog/\(configID)")
    try FileManager.default.createDirectory(at: catalogFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: source, to: catalogFile)
    let model = AppModel(root: root, storage: directory.appendingPathComponent("storage"))
    let catalogOnly = try #require(model.configs.first { $0.id == configID })
    #expect(!model.canRun(catalogOnly))
    model.start(.benchmark, config: catalogOnly)
    #expect(model.error != nil)
    #expect(model.records.isEmpty)
    let unknown = try BenchmarkConfig(
        id: "llm/unknown/macOS_MLX_GPU.json", data: Data(contentsOf: source), isPackaged: true
    )
    #expect(!model.canRun(unknown))
    model.error = nil
    model.start(.benchmark, config: unknown)
    #expect(model.error != nil)
    #expect(model.records.isEmpty)
    let included = try #require(model.runConfigs.first)
    model.probes[included.id] = .unsupported
    #expect(!model.canRun(included))
    model.error = nil
    model.start(.benchmark, config: included)
    #expect(model.error != nil)
    #expect(model.records.isEmpty)
    #expect(!model.isRunning)
}

@Test @MainActor
func runFoldersGroupByPurposeAndSortChronologicallyWithoutOverwriting() throws {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfNames-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: storage) }
        catch { Issue.record(error) }
    }
    let calendar = Calendar(identifier: .gregorian)
    let started = try #require(calendar.date(from: DateComponents(
        year: 2026, month: 1, day: 2, hour: 3, minute: 4, second: 5, nanosecond: 500_000_000
    )))
    let first = try RunRecord.createDirectory(in: storage, mode: .benchmark, started: started)
    let later = try RunRecord.createDirectory(in: storage, mode: .benchmark, started: started.addingTimeInterval(60))
    let check = try RunRecord.createDirectory(in: storage, mode: .enumerate, started: started)
    #expect(first.lastPathComponent == "Platform Base - 2026-01-02_03-04-05.500")
    #expect(later.lastPathComponent == "Platform Base - 2026-01-02_03-05-05.500")
    #expect(check.lastPathComponent == "Platform Base Device Check - 2026-01-02_03-04-05.500")
    #expect([check, later, first].map(\.lastPathComponent).sorted() == [first, later, check].map(\.lastPathComponent))
    let sentinel = first.appendingPathComponent("console.log")
    try Data("existing run".utf8).write(to: sentinel)
    let collision = try RunRecord.createDirectory(in: storage, mode: .benchmark, started: started)
    #expect(collision.lastPathComponent == "\(first.lastPathComponent) - 2")
    #expect(try String(contentsOf: sentinel, encoding: .utf8) == "existing run")

    let legacy = storage.appendingPathComponent("Runs").appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: false)
    let record = RunRecord(
        id: UUID().uuidString, configID: "fixture", title: "Base benchmark", mode: "benchmark",
        started: started, status: "Completed", directory: legacy
    )
    try JSONEncoder().encode(record).write(to: legacy.appendingPathComponent("run.json"))
    let model = AppModel(root: storage.appendingPathComponent("no-runtime"), storage: storage)
    #expect(model.records.first?.directory == legacy)
}

@Test @MainActor
func failedConfigStopsTheQueueWithoutReportingSuiteSuccess() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfSuite-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let root = directory.appendingPathComponent("runtime")
    try fakeRuntime(at: root, failingConfig: 2)
    let model = AppModel(root: root, storage: directory.appendingPathComponent("storage"))
    try #require(model.canRun, "Setup: \(model.setupError ?? "ready"); configs: \(model.configs.count)")
    model.start(.benchmark)
    try await waitForCompletion(model)
    #expect(model.status == "Failed (exit 7)")
    #expect(model.runStartedAt == nil)
    #expect(model.error != nil)
    let record = try #require(model.records.first)
    #expect(record.exitCode == 7)
    #expect(!FileManager.default.fileExists(atPath: record.directory.appendingPathComponent("config-3").path))
}

@Test @MainActor
func cancellingSuiteDoesNotStartLaterConfigs() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfSuite-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let root = directory.appendingPathComponent("runtime")
    try fakeRuntime(at: root, slow: true)
    let model = AppModel(root: root, storage: directory.appendingPathComponent("storage"))
    try #require(model.canRun, "Setup: \(model.setupError ?? "ready"); configs: \(model.configs.count)")
    model.start(.benchmark)
    let deadline = Date().addingTimeInterval(5)
    while model.progressFraction == nil && Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.status == "Downloading Qwen 3 8B and required assets")
    #expect(model.progressFraction == 3.0 / 51.0)
    #expect(model.progressContext == "Config 1/4 · Agentic")
    model.stop()
    try await waitForCompletion(model)
    #expect(model.status == "Cancelled")
    let record = try #require(model.records.first)
    #expect(!FileManager.default.fileExists(atPath: record.directory.appendingPathComponent("config-2").path))
}

@Test @MainActor
func benchmarkSamplesOnlyWhileUtilizationIsExpanded() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfMetrics-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let root = directory.appendingPathComponent("runtime")
    try fakeRuntime(at: root, slow: true)
    let model = AppModel(root: root, storage: directory.appendingPathComponent("storage"))
    try #require(model.canRun)
    #expect(!model.metricsExpanded)
    model.start(.enumerate)
    #expect(!model.metricsExpanded)
    #expect(model.runStartedAt != nil)
    #expect(model.utilization == nil)
    model.stop()
    try await waitForCompletion(model)

    model.start(.benchmark)
    #expect(model.metricsExpanded)
    let start = try #require(model.runStartedAt)
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while model.utilization?.cpuBusyPercent == nil && .now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    let cpu = try #require(model.utilization?.cpuBusyPercent)
    let memory = try #require(model.utilization?.memory)
    #expect((0...100).contains(cpu))
    #expect((1...memory.totalBytes).contains(memory.availableBytes))

    model.metricsExpanded = false
    #expect(model.utilization == nil)
    let elapsedBeforeCollapse = start.duration(to: .now)
    try await Task.sleep(for: .milliseconds(1100))
    #expect(model.isRunning)
    #expect(model.utilization == nil)
    #expect(model.runStartedAt == start)
    #expect(start.duration(to: .now) > elapsedBeforeCollapse + .seconds(1))

    model.metricsExpanded = true
    let resumedDeadline = ContinuousClock.now.advanced(by: .seconds(5))
    while model.utilization?.cpuBusyPercent == nil && .now < resumedDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.utilization?.cpuBusyPercent != nil)

    model.metricsExpanded = false
    model.stop()
    try await waitForCompletion(model)
    #expect(model.runStartedAt == nil)
    #expect(model.utilization == nil)

    let config = try #require(model.runConfigs.first)
    model.start(.benchmark, config: config)
    #expect(model.metricsExpanded)
    #expect(model.runStartedAt != nil)
    #expect(model.utilization == nil)
    model.stop()
    try await waitForCompletion(model)
}

@Test @MainActor
func utilizationSamplesWhileIdleAndClearsWhenCollapsed() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfMetrics-\(UUID().uuidString)")
    let model = AppModel(root: directory, storage: directory)
    #expect(model.utilization == nil)
    model.metricsExpanded = true
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while model.utilization?.cpuBusyPercent == nil && .now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    let cpu = try #require(model.utilization?.cpuBusyPercent)
    #expect((0...100).contains(cpu))
    #expect(!model.isRunning)
    #expect(model.runStartedAt == nil)
    model.metricsExpanded = false
    #expect(model.utilization == nil)
}

@Test
func batteryChargeUsesPresentInternalBatteryEvenOnACPower() throws {
    let description: [String: Any] = [
        kIOPSTypeKey: kIOPSInternalBatteryType,
        kIOPSIsPresentKey: true,
        kIOPSPowerSourceStateKey: kIOPSACPowerValue,
        kIOPSCurrentCapacityKey: 3200,
        kIOPSMaxCapacityKey: 4000
    ]
    let battery = try #require(HostMetrics.Power.Battery(description: description))
    #expect(battery.chargeFraction == 0.8)
    let invalid = description.merging([kIOPSMaxCapacityKey: 0]) { _, new in new }
    #expect(HostMetrics.Power.Battery(description: invalid)?.chargeFraction == nil)
    let boolean = description.merging([kIOPSCurrentCapacityKey: true]) { _, new in new }
    #expect(HostMetrics.Power.Battery(description: boolean)?.chargeFraction == nil)
    let absent = description.merging([kIOPSIsPresentKey: false]) { _, new in new }
    #expect(HostMetrics.Power.Battery(description: absent) == nil)
    let ups = description.merging([kIOPSTypeKey: kIOPSUPSType]) { _, new in new }
    #expect(HostMetrics.Power.Battery(description: ups) == nil)
}

@Test
func memoryUtilizationUsesTheComplementOfAvailableMemory() {
    #expect(HostMetrics.Memory(availableBytes: 60, totalBytes: 80).usedFraction == 0.25)
    #expect(HostMetrics.Memory(availableBytes: 80, totalBytes: 80).usedFraction == 0)
    #expect(HostMetrics.Memory(availableBytes: 0, totalBytes: 80).usedFraction == 1)
    #expect(HostMetrics.Memory(availableBytes: 0, totalBytes: 0).usedFraction == nil)
    #expect(HostMetrics.Memory(availableBytes: 81, totalBytes: 80).usedFraction == nil)
}

@Test
func gpuUtilizationDistinguishesRealZeroFromMissingOrInvalidCounters() {
    #expect(HostMetricsSampler.gpuUtilization(in: ["Device Utilization %": 0]) == 0)
    #expect(HostMetricsSampler.gpuUtilization(in: ["Device Utilization %": 47.5]) == 47.5)
    #expect(HostMetricsSampler.gpuUtilization(in: ["Renderer Utilization %": 25]) == nil)
    #expect(HostMetricsSampler.gpuUtilization(in: ["Device Utilization %": 101]) == nil)
    #expect(HostMetricsSampler.gpuUtilization(in: ["Device Utilization %": true]) == nil)
}

@Test
func cpuBusyUsesCounterDeltasAndHandlesWrap() {
    let prior = CPUTicks(user: UInt32.max - 1, system: 10, idle: 20, nice: 0)
    let next = CPUTicks(user: 1, system: 12, idle: 35, nice: 0)
    #expect(next.busyPercent(since: prior) == 25)
    #expect(next.busyPercent(since: next) == nil)
    let idle = CPUTicks(user: 1, system: 12, idle: 45, nice: 0)
    #expect(idle.busyPercent(since: next) == 0)
}

@Test @MainActor
func fileOnlyExecutorProgressReachesTheCuratedStatusWithoutStdout() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfProgress-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let root = directory.appendingPathComponent("runtime")
    try fakeRuntime(at: root, slow: true, executorProgress: true)
    let model = AppModel(root: root, storage: directory.appendingPathComponent("storage"))
    try #require(model.canRun)
    model.start(.benchmark)
    let deadline = Date().addingTimeInterval(5)
    while !model.status.hasPrefix("Running inference") && Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.status == "Running inference 1 for Qwen 3 8B", "Status: \(model.status); warning: \(model.progressWarning ?? "none")")
    let active = try #require(model.records.first)
    let executorLog = active.directory.appendingPathComponent("config-1/qwen3_executor.log")
    #expect(FileManager.default.fileExists(atPath: executorLog.path))
    #expect(model.progressFraction == nil)
    model.stop()
    try await waitForCompletion(model)
    #expect(model.status == "Cancelled")
}

@Test @MainActor
func missingRuntimeIsAnExplicitNonRunnableSetupState() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = AppModel(root: directory, storage: directory)
    #expect(model.setupError != nil)
    #expect(model.configs.isEmpty)
    #expect(!model.canRun)
    #expect(!model.canCheck)
}

@Test @MainActor
func damagedHistoryDoesNotHideOtherRuns() throws {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfHistory-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: storage) }
        catch { Issue.record(error) }
    }
    let runs = storage.appendingPathComponent("Runs")
    for index in 0..<3 {
        let directory = runs.appendingPathComponent("run-\(index)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let record = RunRecord(
            id: "\(index)", configID: "fixture", title: "Base benchmark", mode: "benchmark",
            started: Date(timeIntervalSince1970: Double(index)), status: "Completed", directory: directory
        )
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("run.json"))
    }
    let first = try #require(FileManager.default.contentsOfDirectory(at: runs, includingPropertiesForKeys: nil).first)
    let damaged = first.appendingPathComponent("run.json")
    try Data("incomplete JSON".utf8).write(to: damaged)
    let model = AppModel(root: storage.appendingPathComponent("no-runtime"), storage: storage)
    #expect(model.records.count == 2)
    #expect(model.records.map(\.started) == model.records.map(\.started).sorted(by: >))
    #expect(model.error?.contains(first.lastPathComponent) == true)
    #expect(try String(contentsOf: damaged, encoding: .utf8) == "incomplete JSON")
}

@Test @MainActor
func deletingRunRemovesFilesAndPersistedHistoryButPreservesOtherData() throws {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfDelete-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: storage) }
        catch { Issue.record(error) }
    }
    for name in ["selected", "other"] {
        let directory = storage.appendingPathComponent("Runs/\(name)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let record = RunRecord(
            id: name, configID: "fixture", title: name, mode: "benchmark",
            started: Date(), status: "Completed",
            directory: name == "selected" ? storage.appendingPathComponent("Cache") : directory
        )
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("run.json"))
        try Data("results".utf8).write(to: directory.appendingPathComponent("results.json"))
    }
    for name in ["Cache", "Runtime"] {
        try FileManager.default.createDirectory(at: storage.appendingPathComponent(name), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: storage.appendingPathComponent("\(name)/sentinel"))
    }
    let model = AppModel(root: storage.appendingPathComponent("Runtime"), storage: storage)
    let selected = try #require(model.records.first { $0.id == "selected" })
    #expect(selected.directory.path == storage.appendingPathComponent("Runs/selected").path)
    model.activeRecordID = selected.id
    #expect(model.canDelete(selected))
    model.deleteRun(selected)
    #expect(model.error == nil)
    #expect(model.records.map(\.id) == ["other"])
    #expect(model.activeRecordID == nil)
    #expect(!FileManager.default.fileExists(atPath: selected.directory.path))
    #expect(FileManager.default.fileExists(atPath: storage.appendingPathComponent("Runs/other/results.json").path))
    for name in ["Cache", "Runtime"] {
        #expect(try String(contentsOf: storage.appendingPathComponent("\(name)/sentinel"), encoding: .utf8) == "keep")
    }
    let restored = AppModel(root: storage.appendingPathComponent("Runtime"), storage: storage)
    #expect(restored.records.map(\.id) == ["other"])
}

@Test @MainActor
func anotherModelCannotRecoverOrDeleteAnActiveRun() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfLiveHistory-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let root = directory.appendingPathComponent("runtime")
    let storage = directory.appendingPathComponent("storage")
    try fakeRuntime(at: root, slow: true)
    let owner = AppModel(root: root, storage: storage)
    try #require(owner.canRun)
    owner.start(.benchmark)
    let record = try #require(owner.records.first)
    let observer = AppModel(root: root, storage: storage)
    #expect(observer.records.first?.status == "Running")
    #expect(!observer.canDelete(record))
    // Even stale in-memory status cannot bypass the owner's directory lock.
    observer.records[0].status = "Completed"
    observer.deleteRun(record)
    #expect(observer.error != nil)
    #expect(observer.records.count == 1)
    #expect(FileManager.default.fileExists(atPath: record.directory.path))
    let saved = try JSONDecoder().decode(
        RunRecord.self, from: Data(contentsOf: record.directory.appendingPathComponent("run.json"))
    )
    #expect(saved.status == "Running")
    owner.stop()
    try await waitForCompletion(owner)
    let finished = AppModel(root: root, storage: storage)
    let finishedRecord = try #require(finished.records.first)
    #expect(finishedRecord.status == "Cancelled")
    #expect(finished.canDelete(finishedRecord))
}

@Test @MainActor
func historyRecoversAStaleRunningRecordWhenNoOwnerHoldsItsLock() throws {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfStaleHistory-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: storage) }
        catch { Issue.record(error) }
    }
    let directory = storage.appendingPathComponent("Runs/stale")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let record = RunRecord(
        id: "stale", configID: "fixture", title: "Stale", mode: "benchmark",
        started: Date(), status: "Running", directory: directory
    )
    try JSONEncoder().encode(record).write(to: directory.appendingPathComponent("run.json"))
    let model = AppModel(root: storage.appendingPathComponent("no-runtime"), storage: storage)
    let restored = try #require(model.records.first)
    #expect(restored.status == "Interrupted")
    #expect(model.canDelete(restored))
    model.deleteRun(restored)
    #expect(model.error == nil)
    #expect(model.records.isEmpty)
}

@Test(arguments: ["active", "outside", "missing", "changed", "symlink"])
@MainActor
func invalidRunDeletionPreservesTheRowAndReportsAnError(_ reason: String) throws {
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfDeleteGuard-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: storage) }
        catch { Issue.record(error) }
    }
    let runs = storage.appendingPathComponent("Runs")
    let outside = storage.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: outside.appendingPathComponent("sentinel"))
    try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
    let directory = reason == "outside" ? outside : runs.appendingPathComponent("selected")
    if reason == "symlink" {
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outside)
    } else if reason != "missing" && reason != "outside" {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let record = RunRecord(
        id: "selected", configID: "fixture", title: "Selected", mode: "benchmark",
        started: Date(), status: reason == "active" ? "Running" : "Completed", directory: directory
    )
    let model = AppModel(root: storage.appendingPathComponent("no-runtime"), storage: storage)
    model.records = [record]
    if reason == "active" {
        model.isRunning = true
        model.activeRecordID = record.id
        #expect(!model.canDelete(record))
    }
    if reason == "changed" {
        let changed = RunRecord(
            id: "another-run", configID: record.configID, title: record.title, mode: record.mode,
            started: record.started, status: record.status, directory: directory
        )
        try JSONEncoder().encode(changed).write(to: directory.appendingPathComponent("run.json"))
    }
    model.deleteRun(record)
    #expect(model.records.count == 1)
    #expect(model.error != nil)
    #expect(try String(contentsOf: outside.appendingPathComponent("sentinel"), encoding: .utf8) == "keep")
    if reason != "missing" { #expect(FileManager.default.fileExists(atPath: directory.path)) }
}

@Test @MainActor
func dockIconPreservesDetailAndNativeTransparentPadding() throws {
    let image = Branding.dockIcon
    var bounds = NSRect(origin: .zero, size: image.size)
    let cgImage = try #require(image.cgImage(forProposedRect: &bounds, context: nil, hints: nil))
    #expect(cgImage.width >= 512)
    let bitmap = NSBitmapImageRep(cgImage: cgImage)
    let visible = (0..<bitmap.pixelsWide).filter {
        (bitmap.colorAt(x: $0, y: bitmap.pixelsHigh / 2)?.alphaComponent ?? 0) > 0.5
    }
    let first = try #require(visible.first)
    let last = try #require(visible.last)
    let inset = Double(first) / Double(bitmap.pixelsWide)
    let coverage = Double(last - first + 1) / Double(bitmap.pixelsWide)
    #expect((0.08...0.12).contains(inset))
    #expect((0.78...0.82).contains(coverage))
}
