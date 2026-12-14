import Foundation
import Testing
@testable import BenchmarkCore

private func config(
    _ id: String = "llm/qwen3/macOS_MLX_GPU.json", packaged: Bool = true, provider: String = "MLX"
) throws -> BenchmarkConfig {
    try BenchmarkConfig(
        id: id,
        data: Data("""
        {"SystemConfig":{"Comment":"MLX Qwen"},"Scenarios":[
          {"Name":"qwen3","Models":[{"ModelName":"Qwen3-8B-MLX-4bit"}],
           "ExecutionProviders":[{"Name":"\(provider)","Config":{"device_type":"GPU"}}]}]}
        """.utf8),
        isPackaged: packaged
    )
}

private let apple = Hardware(chip: "Apple M4", architecture: "arm64", memoryGB: 16, gpu: "Apple M4", os: "macOS 15")

@Test func hardwareMatchingDoesNotOfferForeignOrUnpackagedConfigs() throws {
    #expect(try config().hardwareMismatch(apple) == nil)
    #expect(try config("llm/qwen3/Intel_WindowsML_GPU.json").hardwareMismatch(apple) != nil)
    #expect(try config("llm/qwen3/iOS_MLX_GPU.json").hardwareMismatch(apple) != nil)
    #expect(try config(packaged: false).hardwareMismatch(apple) != nil)
    #expect(try config().hardwareMismatch(Hardware(chip: "Intel", architecture: "x86_64", memoryGB: 16, gpu: "AMD", os: "macOS 14")) != nil)
    #expect(try config().hardwareMismatch(Hardware(chip: "Apple", architecture: "arm64", memoryGB: 16, gpu: nil, os: "macOS 14")) != nil)
}

@Test func baseSuiteIncludesEveryStandardWorkloadButNoExtendedExperimentalOrAlternateBackend() throws {
    let standard = [
        "agentic/qwen3/macOS_MLX_GPU.json",
        "image-gen/flux2klein/macOS_MLX_GPU.json",
        "llm/phi4mini/macOS_MLX_GPU.json",
        "llm/qwen3/macOS_MLX_GPU.json"
    ]
    let configs = try standard.map { try config($0) } + [
        config("llm/experimental/qwen3/macOS_MLX_GPU.json"),
        config("llm/extended/Llama3.1/macOS_MLX_GPU.json"),
        config("llm/qwen3/macOS_llamacpp-Metal_GPU.json", provider: "llama-cpp"),
        config("llm/qwen3/iOS_MLX_GPU.json"),
        config("llm/qwen3/Windows_MLX_GPU.json"),
        config("llm/other/macOS_MLX_GPU.json", packaged: false)
    ]
    #expect(BenchmarkConfig.baseSuite(from: configs, hardware: apple).map(\.id) == standard)
    #expect(try config("llm/extended/Llama3.1/macOS_MLX_GPU.json").category == "Extended")
    #expect(throws: (any Error).self) {
        try BenchmarkConfig(id: "broken", data: Data(#"{"SystemConfig":{},"Scenarios":[]}"#.utf8), isPackaged: true)
    }
}

@Test func commandUsesExactConfigAndSeparateWritableLocations() throws {
    let command = Command(
        root: URL(fileURLWithPath: "/runtime with spaces"), config: try config(),
        dataDirectory: URL(fileURLWithPath: "/cache"), outputDirectory: URL(fileURLWithPath: "/runs/1"),
        mode: .enumerate
    )
    #expect(command.arguments == [
        "--config", "/runtime with spaces/llm/qwen3/macOS_MLX_GPU.json",
        "--data-dir", "/cache", "--output-dir", "/runs/1", "--pause", "false", "--prompts", "base",
        "--download_behaviour", "normal", "--enumerate-devices"
    ])
    #expect(command.executable.path == "/runtime with spaces/mlperf-mac")
}

@Test func probeRequiresPositiveDeviceEvidenceNotJustSuccessfulExit() {
    #expect(ProbeResult.parse(output: "", exitCode: 0) == .inconclusive)
    #expect(ProbeResult.parse(output: "Device ID: 0, Device Name: Apple M4", exitCode: 1) == .inconclusive)
    #expect(ProbeResult.parse(output: "Device ID: 0, Device Name: Apple M4 (not supported: RAM)", exitCode: 0) == .unsupported)
    #expect(ProbeResult.parse(output: "Device ID: 0, Device Name: Apple M4", exitCode: 0) == .supported)
    #expect(ProbeResult.parse(output: """
    Device ID: 0, Device Name: A (not supported: feature)
    Device ID: 1, Device Name: B
    """, exitCode: 0) == .supported)
}

@Test func processDrainsStdoutAndStderrAndReportsNonzeroExit() async {
    let session = CommandSession()
    let command = Command(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "printf hello; printf problem >&2; exit 7"],
        workingDirectory: FileManager.default.temporaryDirectory
    )
    var output = Data()
    var exit: Int32?
    for await event in session.events(for: command) {
        switch event {
        case .output(let data): output.append(data)
        case .finished(let code): exit = code
        case .failed(let message): Issue.record(Comment(rawValue: message))
        }
    }
    #expect(String(decoding: output, as: UTF8.self) == "helloproblem")
    #expect(exit == 7)
}

@Test func processLaunchFailureIsExplicit() async {
    let session = CommandSession()
    let command = Command(
        executable: URL(fileURLWithPath: "/nonexistent/mlperf-mac"), arguments: [],
        workingDirectory: FileManager.default.temporaryDirectory
    )
    var failed = false
    for await event in session.events(for: command) {
        if case .failed = event { failed = true }
        if case .finished = event { Issue.record("Launch failure must not look like a completed run") }
    }
    #expect(failed)
}

@Test func cancellingOwnedProcessCompletesTheStream() async {
    let session = CommandSession()
    let command = Command(
        executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
        workingDirectory: FileManager.default.temporaryDirectory
    )
    let cancellation = Task {
        try await Task.sleep(for: .milliseconds(150))
        session.cancel()
    }
    var finished = false
    for await event in session.events(for: command) {
        if case .finished(let code) = event {
            #expect(code != 0)
            finished = true
        }
    }
    do { try await cancellation.value }
    catch { Issue.record(error) }
    #expect(finished)
}

@Test func cancellationEscalatesToDescendantsEvenAfterTheCliExits() async throws {
    let session = CommandSession()
    let command = Command(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "/bin/sleep 8 & printf started; wait"],
        workingDirectory: FileManager.default.temporaryDirectory
    )
    let started = Date()
    var cancelled = false
    var finished = false
    for await event in session.events(for: command) {
        switch event {
        case .output:
            if !cancelled {
                try await Task.sleep(for: .milliseconds(150))
                session.cancel()
                cancelled = true
            }
        case .finished(let code):
            #expect(code != 0)
            finished = true
        case .failed(let message): Issue.record(Comment(rawValue: message))
        }
    }
    #expect(cancelled && finished)
    #expect(Date().timeIntervalSince(started) < 7.5, "Cancellation must not wait for the background subprocess's eight-second sleep.")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MLPERF_TEST_RUNTIME_DIR"] != nil))
func installedReleaseCatalogLoadsAndKeepsArchiveConfigsRunnable() throws {
    let path = try #require(ProcessInfo.processInfo.environment["MLPERF_TEST_RUNTIME_DIR"])
    let catalog = try Catalog(root: URL(fileURLWithPath: path))
    #expect(catalog.configs.count >= 100)
    #expect(catalog.configs.filter(\.isPackaged).count == catalog.installation.packagedConfigs.count)
    #expect(BenchmarkConfig.baseSuite(from: catalog.configs, hardware: apple).map(\.id) == [
        "agentic/qwen3/macOS_MLX_GPU.json",
        "image-gen/flux2klein/macOS_MLX_GPU.json",
        "llm/phi4mini/macOS_MLX_GPU.json",
        "llm/qwen3/macOS_MLX_GPU.json"
    ])
    #expect(catalog.configs.contains { !$0.isPackaged && $0.id.contains("WindowsML") })
}
