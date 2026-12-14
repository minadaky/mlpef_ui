import Foundation
import Testing
@testable import BenchmarkCore

@Test func curatesTheActualDownloadProtocolWithoutCallingFilesPrompts() {
    var parser = CLIProgressParser()
    parser.receive(Data("""
    Starting to run scenario qwen3, model Qwen 3 8B
    Checking disk space before downloading...
    Downloading necessary files...
    Download safetensors.zip (Task 3/51) finished in 00:02:40.000 seconds
    Overall Progress: [3 files downloaded, 0 skipped, 0 failed]

    """.utf8))
    #expect(parser.progress.phase == .downloading)
    #expect(parser.progress.title(model: "Qwen 3 8B") == "Downloading Qwen 3 8B and required assets")
    #expect(parser.progress.detail == "3/51 files processed · Last finished: safetensors.zip")
    #expect(parser.progress.fraction == 3.0 / 51.0)
    #expect(parser.progress.inferenceCount == 0)
}

@Test func streamHandlesSplitUTF8CarriageReturnsAndAnsiUpdates() {
    var parser = CLIProgressParser()
    let data = Data("\u{1B}[ADownloading necessary files...\r\nDownload modèle.zip (Task 2/8) finished in 00:00:01.000 seconds\r".utf8)
    for byte in data { parser.receive(Data([byte])) }
    #expect(parser.progress.detail == "2/8 files processed · Last finished: modèle.zip")
    #expect(parser.progress.fraction == 0.25)
    parser.receive(Data("Unpacking downloaded files...".utf8))
    #expect(parser.progress.phase == .downloading)
    parser.finish(source: .console)
    #expect(parser.progress.phase == .unpacking)
    #expect(parser.progress.fraction == nil)
}

@Test func reportsPerFilePercentOnlyWhenTheCliActuallyProvidesIt() {
    var parser = CLIProgressParser()
    parser.receive(Data("Running Download safetensors.zip - ET: 00:00:05 - Progress: [==          ] 17%\r".utf8))
    #expect(parser.progress.detail == "safetensors.zip · 17% of this file")
    #expect(parser.progress.fraction == 0.17)
    parser.receive(Data("Overall Progress: [All files were already downloaded]\n".utf8))
    #expect(parser.progress.detail == "All required files are cached.")
    #expect(parser.progress.fraction == 1)
}

@Test func phasesDoNotReuseStaleDownloadCountersOrCompleteTheRunEarly() {
    var parser = CLIProgressParser()
    parser.receive(Data("Download config.json (Task 1/2) finished in 1 seconds\nVerifying files...\n".utf8))
    #expect(parser.progress.phase == .verifying)
    #expect(parser.progress.fraction == nil)
    parser.receive(Data("Preparing to run the benchmark for the EP MLX{}\n".utf8))
    #expect(parser.progress.phase == .preparing)
    parser.receive(Data("Finished running scenario qwen3, model Qwen in 5 seconds\n".utf8))
    #expect(parser.progress.phase == .finalizing)
    parser.receive(Data("[12-14-2026 13:20:38.067] qwen3 INFO  - power_begin\n".utf8), source: .executor)
    #expect(parser.progress.phase == .finalizing)
}

@Test func executorUpdatesCountInferenceCallsNotReferenceEntriesAsTotalPrompts() {
    var parser = CLIProgressParser()
    parser.receive(Data("""
    [12-14-2026 13:20:38.067] qwen3 INFO  - power_begin
    [12-14-2026 13:20:39.067] qwen3 DEBUG - Running tools

    """.utf8), source: .executor)
    #expect(parser.progress.phase == .tools)
    parser.receive(Data("""
    [12-14-2026 13:20:40.067] qwen3 INFO  - power_begin
    [12-14-2026 13:20:41.067] qwen3 INFO  - Validating prompt results 9/1000

    """.utf8), source: .executor)
    #expect(parser.progress.inferenceCount == 2)
    #expect(parser.progress.title(model: "Qwen") == "Validating prompt result 10 for Qwen")
    #expect(parser.progress.detail == "The CLI's reference-result count is not a total for this run.")
    #expect(parser.progress.fraction == nil)
    parser.receive(Data("[12-14-2026 13:20:42.067] qwen3 INFO  - power_begin\n".utf8), source: .executor)
    #expect(parser.progress.title(model: "Qwen") == "Running inference 3 for Qwen")
    parser.receive(Data("Downloading necessary files...\nDownload model.zip (Task 2/8) finished in 1 seconds\n".utf8))
    #expect(parser.progress.title(model: "Qwen") == "Running inference 3 for Qwen")
    #expect(parser.progress.fraction == nil)
}

@Test func ignoresUnknownModelOutputAndInvalidCounts() {
    var parser = CLIProgressParser()
    parser.receive(Data("Running tools\nValidating prompt results 9/1000\n".utf8), source: .executor)
    parser.receive(Data("Download model.zip (Task 8/0) finished in 1 seconds\n".utf8))
    parser.receive(Data("Download model.zip (Task 8/2) finished in 1 seconds\n".utf8))
    parser.receive(Data("Overall Progress: [============] 100% (1/1 benchmark(s) completed)\n".utf8))
    #expect(parser.progress.phase == .starting)
    #expect(parser.progress.fraction == nil)
    parser.receive(Data(repeating: 65, count: 100_000), source: .executor)
    parser.receive(Data("\n[12-14-2026 13:20:42.067] qwen3 INFO  - power_begin\n".utf8), source: .executor)
    #expect(parser.progress.inferenceCount == 1)
}

@Test func executorTailWaitsForCreationAndReadsOnlyNewBytes() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfProgress-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    let log = directory.appendingPathComponent("qwen3_executor.log")
    var tail = ExecutorLogTail(urls: [log])
    #expect(try tail.readAvailable().isEmpty)
    try Data("first\n".utf8).write(to: log)
    #expect(try tail.readAvailable() == [Data("first\n".utf8)])
    #expect(try tail.readAvailable().isEmpty)
    let handle = try FileHandle(forWritingTo: log)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("second\n".utf8))
    try handle.close()
    #expect(try tail.readAvailable() == [Data("second\n".utf8)])
    try Data("reset\n".utf8).write(to: log)
    #expect(try tail.readAvailable() == [Data("reset\n".utf8)])
}
