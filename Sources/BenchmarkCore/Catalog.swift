import Foundation

public struct Installation: Decodable, Sendable {
    public let version: String
    public let platform: String
    public let catalogRevision: String
    public let packagedConfigs: [String]
}

public struct BenchmarkConfig: Identifiable, Sendable {
    public let id: String
    public let comment: String
    public let scenarios: [String]
    public let models: [String]
    public let providers: [String]
    public let isPackaged: Bool

    public var category: String {
        if id.contains("/experimental/") { return "Experimental" }
        if id.contains("/extended/") { return "Extended" }
        return "Standard"
    }
    public var workload: String {
        switch id.split(separator: "/").first {
        case "agentic": return "Agentic"
        case "image-gen": return "Image generation"
        case "vlm": return "Vision + language"
        default: return "Language"
        }
    }
    public var modelTitle: String {
        switch scenarios.first?.lowercased() {
        case "phi4mini": return "Phi 4 Mini"
        case "qwen3": return "Qwen 3 8B"
        case "llama3", "llama3.1": return "Llama 3.1 8B"
        case "flux2klein": return "FLUX.2 Klein 4B"
        default: return models.first ?? scenarios.first ?? id
        }
    }
    public var providerTitle: String { providers.joined(separator: ", ") }
    public var isBaseConfig: Bool {
        category == "Standard" && providers == ["MLX"]
    }

    public static func baseSuite(from configs: [BenchmarkConfig], hardware: Hardware) -> [BenchmarkConfig] {
        configs.filter { $0.isBaseConfig && $0.hardwareMismatch(hardware) == nil }
            .sorted { $0.id < $1.id }
    }

    public func hardwareMismatch(_ hardware: Hardware) -> String? {
        guard URL(fileURLWithPath: id).lastPathComponent.hasPrefix("macOS_") else {
            return "This configuration targets another platform."
        }
        guard hardware.architecture == "arm64" else {
            return "The official Mac runtime requires Apple silicon."
        }
        guard hardware.gpu != nil else { return "No Metal-capable GPU was detected." }
        guard isPackaged else { return "Not included in the installed Mac runtime." }
        return nil
    }

    private struct Document: Decodable {
        struct System: Decodable { let Comment: String? }
        struct Scenario: Decodable {
            struct Model: Decodable { let ModelName: String }
            struct Provider: Decodable { let Name: String }
            let Name: String
            let Models: [Model]
            let ExecutionProviders: [Provider]
        }
        let SystemConfig: System
        let Scenarios: [Scenario]
    }

    public init(id: String, data: Data, isPackaged: Bool) throws {
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard !document.Scenarios.isEmpty,
              document.Scenarios.allSatisfy({ !$0.Models.isEmpty && !$0.ExecutionProviders.isEmpty }) else {
            throw CatalogError.invalidConfig(id)
        }
        self.id = id
        self.comment = document.SystemConfig.Comment ?? id
        self.scenarios = document.Scenarios.map(\.Name)
        self.models = document.Scenarios.flatMap(\.Models).map(\.ModelName)
        self.providers = Array(Set(document.Scenarios.flatMap(\.ExecutionProviders).map(\.Name))).sorted()
        self.isPackaged = isPackaged
    }
}

public enum CatalogError: LocalizedError {
    case invalidConfig(String)
    case invalidInstallation

    public var errorDescription: String? {
        switch self {
        case .invalidConfig(let path): return "Cannot read configuration: \(path)"
        case .invalidInstallation: return "Expected an MLPerf Client 2.5 Mac installation. Install the client or reload a valid runtime."
        }
    }
}

public struct Catalog: Sendable {
    public let installation: Installation
    public let configs: [BenchmarkConfig]

    public init(root: URL) throws {
        installation = try JSONDecoder().decode(
            Installation.self, from: Data(contentsOf: root.appendingPathComponent("installation.json"))
        )
        guard installation.version == "2.5", installation.platform == "macos",
              FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("mlperf-mac").path) else {
            throw CatalogError.invalidInstallation
        }
        let catalogRoot = root.appendingPathComponent("catalog").resolvingSymlinksInPath()
        // Enumeration errors must not silently produce a partial catalog.
        func files(in directory: URL) throws -> [URL] {
            try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ).flatMap { url -> [URL] in
                if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    return try files(in: url)
                }
                return url.pathExtension == "json" ? [url] : []
            }
        }
        let packaged = Set(installation.packagedConfigs)
        configs = try files(in: catalogRoot).map { url in
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(catalogRoot.path + "/") else {
                throw CatalogError.invalidConfig(url.path)
            }
            let relative = String(path.dropFirst(catalogRoot.path.count + 1))
            let isPackaged = packaged.contains(relative)
            // Use the archive copy, not the browsing catalog, for runnable metadata.
            let source = isPackaged ? root.appendingPathComponent(relative) : url
            return try BenchmarkConfig(id: relative, data: Data(contentsOf: source), isPackaged: isPackaged)
        }.sorted { $0.id < $1.id }
        let missing = packaged.subtracting(configs.map(\.id))
        guard !configs.isEmpty, missing.isEmpty else {
            throw CatalogError.invalidConfig("Catalog missing: \(missing.sorted().joined(separator: ", "))")
        }
    }
}
