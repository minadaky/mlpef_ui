import Foundation

public struct ResultMetric: Identifiable, Sendable {
    public let name: String
    public let value: Double
    public var id: String { name }

    public var unit: String {
        switch name {
        case "Geomean 2nd+ Token Generation Rate", "Avg 2nd+ Token Generation Rate": "tokens/s"
        case "Avg Generated Tokens", "Avg Input Tokens", "Context Window Size": "tokens"
        case "Images Per Minute": "images/min"
        case "Steps Per Second": "steps/s"
        case "Geomean Time to First Token", "Avg Time to First Token",
             "Avg Expected Duration", "Avg Tools Duration", "Avg VLM Calls Duration",
             "Avg Inference Duration", "Avg End-to-End Seconds", "Min End-to-End Seconds",
             "Max End-to-End Seconds", "Stdev End-to-End Seconds", "First Step Seconds",
             "Setup Load Seconds", "Setup Warmup Seconds": "s"
        default: "unit not specified"
        }
    }
}

public struct ResultCategory: Identifiable, Sendable {
    public let name: String
    public let metrics: [ResultMetric]
    public let isAgentic: Bool
    public var id: String { name }
}

public struct BenchmarkResults: Decodable, Sendable {
    public let model: String
    public let scenario: String
    public let provider: String?
    public let success: Bool
    public let verified: Bool?
    public let errorMessage: String?
    public let duration: String?
    public let build: String?
    public let cpu: String?
    public let memoryBytes: Double?
    public let iterations: Int?
    public let warmup: Int?
    public let isImage: Bool
    public let summary: [ResultMetric]
    public let categories: [ResultCategory]
    public let imageDetails: [ResultMetric]

    public var workload: String {
        if isImage { return "Image generation" }
        return categories.contains(where: \.isAgentic) ? "Agentic" : "Language"
    }

    private enum Keys: String, CodingKey {
        case model = "Model Name", scenario = "Scenario Name", provider = "Execution Provider Name"
        case success = "Benchmark Success", verified = "Results Verified", errorMessage = "Error Message"
        case duration = "Benchmark Duration", build = "BuildVer", cpu = "SysInfo_CPUModel"
        case memoryBytes = "SysInfo_RAMTotal", iterations = "Iterations", warmup = "WarmUp"
        case isImage = "Is Image Benchmark", overall = "overall_results", categories = "category_results"
    }

    private struct MetricKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private struct Performance: Decodable {
        let metrics: [ResultMetric]
        let isAgentic: Bool

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: MetricKey.self)
            isAgentic = try values.decodeIfPresent(Bool.self, forKey: MetricKey("Is Agentic")) ?? false
            metrics = try values.allKeys.filter { $0.stringValue != "Is Agentic" }
                .sorted { $0.stringValue < $1.stringValue }
                .map { ResultMetric(name: $0.stringValue, value: try values.decode(Double.self, forKey: $0)) }
        }
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        model = try values.decode(String.self, forKey: .model)
        scenario = try values.decode(String.self, forKey: .scenario)
        provider = try values.decodeIfPresent(String.self, forKey: .provider)
        success = try values.decode(Bool.self, forKey: .success)
        verified = try values.decodeIfPresent(Bool.self, forKey: .verified)
        errorMessage = try values.decodeIfPresent(String.self, forKey: .errorMessage)
        duration = try values.decodeIfPresent(String.self, forKey: .duration)
        build = try values.decodeIfPresent(String.self, forKey: .build)
        cpu = try values.decodeIfPresent(String.self, forKey: .cpu)
        memoryBytes = try values.decodeIfPresent(Double.self, forKey: .memoryBytes)
        iterations = try values.decodeIfPresent(Int.self, forKey: .iterations)
        warmup = try values.decodeIfPresent(Int.self, forKey: .warmup)
        isImage = try values.decodeIfPresent(Bool.self, forKey: .isImage) ?? false
        let performance = try values.decodeIfPresent([String: Performance].self, forKey: .categories) ?? [:]
        categories = performance.sorted { $0.key < $1.key }.map {
            ResultCategory(name: $0.key, metrics: $0.value.metrics, isAgentic: $0.value.isAgentic)
        }
        let metrics = try decoder.container(keyedBy: MetricKey.self)
        func read(_ names: [String]) throws -> [ResultMetric] {
            try names.compactMap { name in
                try metrics.decodeIfPresent(Double.self, forKey: MetricKey(name))
                    .map { ResultMetric(name: name, value: $0) }
            }
        }
        if isImage {
            summary = try read(["Images Per Minute", "Avg End-to-End Seconds", "Steps Per Second"])
            imageDetails = try read([
                "Min End-to-End Seconds", "Max End-to-End Seconds", "Stdev End-to-End Seconds",
                "First Step Seconds", "Setup Load Seconds", "Setup Warmup Seconds"
            ])
        } else {
            summary = try values.decodeIfPresent(Performance.self, forKey: .overall)?.metrics ?? []
            imageDetails = []
        }
    }
}

public struct ConfigResults: Identifiable, Sendable {
    public let configID: String
    public let file: URL
    public let results: BenchmarkResults?
    public let error: String?
    public var id: String { file.path }

    public static func load(directory: URL, configIDs: [String]) -> [ConfigResults] {
        configIDs.enumerated().map { index, configID in
            let file = directory.appendingPathComponent("config-\(index + 1)/results.json")
            do {
                let results = try JSONDecoder().decode(BenchmarkResults.self, from: Data(contentsOf: file))
                return ConfigResults(configID: configID, file: file, results: results, error: nil)
            } catch {
                return ConfigResults(
                    configID: configID, file: file, results: nil,
                    error: "Could not read \(file.lastPathComponent): \(error.localizedDescription)"
                )
            }
        }
    }
}
