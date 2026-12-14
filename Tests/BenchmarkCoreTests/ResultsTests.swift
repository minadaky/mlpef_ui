import Foundation
import Testing
@testable import BenchmarkCore

private func decodeResults(_ fields: String) throws -> BenchmarkResults {
    try JSONDecoder().decode(BenchmarkResults.self, from: Data("""
    {"Model Name":"Fixture","Scenario Name":"fixture","Benchmark Success":true,\(fields)}
    """.utf8))
}

@Test func languageResultsPreserveReportedMetricsAndVerification() throws {
    let results = try decodeResults("""
    "Results Verified":false,"SysInfo_CPUModel":"Recorded Mac","SysInfo_RAMTotal":51539607552,
    "overall_results":{"Geomean Time to First Token":0.502,"Geomean 2nd+ Token Generation Rate":128.914,
    "Avg Generated Tokens":195},
    "category_results":{"Code Analysis":{"Avg Time to First Token":1.244,"Is Agentic":false}}
    """)
    #expect(results.workload == "Language")
    #expect(results.success)
    #expect(results.verified == false)
    #expect(results.cpu == "Recorded Mac")
    #expect(results.memoryBytes == 51539607552)
    let rate = try #require(results.summary.first { $0.name == "Geomean 2nd+ Token Generation Rate" })
    #expect(rate.value == 128.914)
    #expect(rate.unit == "tokens/s")
    #expect(results.categories.first?.metrics.first?.unit == "s")
}

@Test func agenticResultsDoNotInventAnOverallScore() throws {
    let results = try decodeResults("""
    "overall_results":null,"category_results":{
    "SWE Agent":{"Avg Expected Duration":67.174,"Avg Tools Duration":5.048,"Is Agentic":true},
    "Data Analyst Agent":{"Avg Input Tokens":14005,"Is Agentic":true}}
    """)
    #expect(results.workload == "Agentic")
    #expect(results.summary.isEmpty)
    #expect(results.verified == nil)
    #expect(results.categories.map(\.name) == ["Data Analyst Agent", "SWE Agent"])
    #expect(results.categories[0].metrics[0].unit == "tokens")
    #expect(results.categories[1].metrics.map(\.value) == [67.174, 5.048])
}

@Test func imageResultsKeepThroughputAndTimingUnitsAndMissingMetrics() throws {
    let results = try decodeResults("""
    "Is Image Benchmark":true,"Images Per Minute":2.42,"Avg End-to-End Seconds":24.754,
    "Steps Per Second":0,"Setup Warmup Seconds":379.666
    """)
    #expect(results.workload == "Image generation")
    #expect(results.summary.map(\.unit) == ["images/min", "s", "steps/s"])
    #expect(results.summary.map(\.value) == [2.42, 24.754, 0])
    #expect(results.imageDetails.map(\.name) == ["Setup Warmup Seconds"])
    #expect(results.categories.isEmpty)
}

@Test func unavailableOrMalformedResultsDoNotHideReadableConfigs() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfResults-\(UUID().uuidString)")
    defer {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
    for index in [1, 3] {
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("config-\(index)"), withIntermediateDirectories: true
        )
    }
    try Data("""
    {"Model Name":"Saved model","Scenario Name":"saved","Benchmark Success":false,
    "Error Message":"Inference failed","overall_results":null}
    """.utf8).write(to: directory.appendingPathComponent("config-1/results.json"))
    try Data("{}".utf8).write(to: directory.appendingPathComponent("config-3/results.json"))
    let entries = ConfigResults.load(directory: directory, configIDs: ["llm/saved.json", "missing.json", "malformed.json"])
    #expect(entries.count == 3)
    #expect(entries[0].results?.success == false)
    #expect(entries[0].results?.errorMessage == "Inference failed")
    #expect(entries[0].error == nil)
    #expect(entries[1].results == nil)
    #expect(entries[1].error?.contains("Could not read results.json") == true)
    #expect(entries[2].results == nil)
    #expect(entries[2].error != nil)
    #expect(entries.map(\.configID) == ["llm/saved.json", "missing.json", "malformed.json"])
}

@Test func malformedMetricIsReportedRatherThanCoercedToZero() throws {
    #expect(throws: DecodingError.self) {
        try decodeResults(#""overall_results":{"Geomean Time to First Token":"invalid"}"#)
    }
    let results = try decodeResults(#""overall_results":{"Future Metric":12.5}"#)
    #expect(results.summary.first?.unit == "unit not specified")
}
