import Foundation

public enum ProgressSource: Sendable {
    case console, executor
}

public struct BenchmarkProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case starting, checkingDisk, downloading, unpacking, preparing, verifying
        case checkingDevices, running, tools, validating, finalizing
    }

    public fileprivate(set) var phase: Phase = .starting
    public fileprivate(set) var detail: String?
    public fileprivate(set) var fraction: Double?
    public fileprivate(set) var inferenceCount = 0
    public fileprivate(set) var validationNumber: Int?

    public func title(model: String) -> String {
        switch phase {
        case .starting: return "Starting \(model)"
        case .checkingDisk: return "Checking disk space for \(model)"
        case .downloading: return "Downloading \(model) and required assets"
        case .unpacking: return "Unpacking files for \(model)"
        case .preparing: return "Preparing \(model)"
        case .verifying: return "Verifying files for \(model)"
        case .checkingDevices: return "Checking device support for \(model)"
        case .running:
            return inferenceCount > 0 ? "Running inference \(inferenceCount) for \(model)" : "Running \(model)"
        case .tools: return "Running agentic tools for \(model)"
        case .validating:
            return validationNumber.map { "Validating prompt result \($0) for \(model)" } ?? "Validating prompt results for \(model)"
        case .finalizing: return "Finalizing results for \(model)"
        }
    }
}

/// Parses the v2.5 CLI protocol; unknown lines never replace curated status.
public struct CLIProgressParser: Sendable {
    public private(set) var progress = BenchmarkProgress()
    private var consoleLines = ProgressLines()
    private var executorLines = ProgressLines()

    public init() {}

    public mutating func receive(_ data: Data, source: ProgressSource = .console) {
        let lines = source == .console ? consoleLines.receive(data) : executorLines.receive(data)
        for line in lines { parse(line, source: source) }
    }

    public mutating func finish(source: ProgressSource) {
        let line = source == .console ? consoleLines.finish() : executorLines.finish()
        if let line { parse(line, source: source) }
    }

    private mutating func phase(_ phase: BenchmarkProgress.Phase, detail: String? = nil, fraction: Double? = nil) {
        progress.phase = phase
        progress.detail = detail
        progress.fraction = fraction
        progress.validationNumber = nil
    }

    private mutating func parse(_ raw: String, source: ProgressSource) {
        let line = raw.replacingOccurrences(
            of: #"\x1B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression
        ).trimmingCharacters(in: .whitespaces)
        if source == .executor {
            // Executor logs include model-generated multiline text. Only
            // timestamped logger records with exact known messages are used.
            guard let fields = captures(
                #"^\[[^\]]+\]\s+\S+\s+(?:TRACE|DEBUG|INFO|WARN|ERROR|FATAL)\s+- (.*)$"#, in: line
            ) else { return }
            parseExecutor(fields[0])
            return
        }
        if line.hasPrefix("Finished running scenario ") {
            phase(.finalizing)
            return
        }
        // Executor files can be read before earlier, buffered console output.
        guard progress.inferenceCount == 0 else { return }
        if line == "Checking disk space before downloading..." {
            phase(.checkingDisk)
        } else if line == "Downloading necessary files..." {
            phase(.downloading, detail: "Waiting for file progress; large model files can take several minutes.")
        } else if let task = captures(#"^Download (.+) \(Task ([0-9]+)/([0-9]+)\) finished in .+ seconds$"#, in: line),
                  let completed = Int(task[1]), let total = Int(task[2]), total > 0, completed <= total {
            phase(
                .downloading,
                detail: "\(completed)/\(total) files processed · Last finished: \(String(task[0].prefix(120)))",
                fraction: Double(completed) / Double(total)
            )
        } else if let file = captures(
            #"^(?:Running|Initializing|Completed) Download (.+?) - ET: .+? - Progress: \[[= ]*\] ([0-9]+)%$"#, in: line
        ), let percent = Int(file[1]), (0...100).contains(percent) {
            phase(.downloading, detail: "\(String(file[0].prefix(120))) · \(percent)% of this file", fraction: Double(percent) / 100)
        } else if line == "Overall Progress: [All files were already downloaded]" {
            phase(.downloading, detail: "All required files are cached.", fraction: 1)
        } else if line == "Overall Progress: [All files were downloaded successfully]" {
            phase(.downloading, detail: "All required files have downloaded.", fraction: 1)
        } else if line == "Unpacking downloaded files..." {
            phase(.unpacking)
        } else if line == "Preparing for inferences execution..." {
            phase(.preparing, detail: "Loading execution-provider dependencies and model assets.")
        } else if line == "Verifying files..." {
            phase(.verifying)
        } else if line.hasPrefix("Enumerating devices for ") {
            phase(.checkingDevices)
        } else if line.hasPrefix("Preparing to run the benchmark for the EP ") {
            phase(.preparing, detail: "Initializing the model; the CLI may be quiet during loading.")
        } else if line.hasPrefix("Running benchmarks for EPs ") {
            phase(.running, detail: "Waiting for executor progress.")
        }
    }

    private mutating func parseExecutor(_ message: String) {
        guard progress.phase != .finalizing else { return }
        if message == "power_begin" {
            progress.inferenceCount += 1
            phase(.running, detail: "Inference calls include warm-up and repeat iterations; the CLI does not report a total.")
        } else if message == "Running agentic inference" {
            phase(.running, detail: "Generating the next agentic response.")
        } else if message == "Running tools" {
            phase(.tools, detail: "Executing the agentic workload's tools.")
        } else if let validation = captures(#"^Validating prompt results ([0-9]+)/([0-9]+)$"#, in: message),
                  let index = Int(validation[0]), let referenceCount = Int(validation[1]) {
            phase(.validating, detail: "The CLI's reference-result count is not a total for this run.")
            if referenceCount > 0, index < referenceCount {
                progress.validationNumber = index + 1
            }
        } else if message.hasPrefix("Running MLX on "), message.contains(" iterations.") {
            phase(.running, detail: "Loading the model and starting inference.")
        }
    }
}

private func captures(_ pattern: String, in string: String) -> [String]? {
    let expression: NSRegularExpression
    do { expression = try NSRegularExpression(pattern: pattern) }
    catch { preconditionFailure("Invalid built-in progress pattern: \(error)") }
    guard let match = expression.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)) else {
        return nil
    }
    return (1..<match.numberOfRanges).compactMap { index in
        Range(match.range(at: index), in: string).map { String(string[$0]) }
    }
}

/// Keeps UTF-8 bytes intact across reads and recognizes terminal CR updates.
private struct ProgressLines: Sendable {
    private var pending = Data()
    private var discardingLongLine = false
    private let limit = 65_536

    mutating func receive(_ data: Data) -> [String] {
        pending.append(data)
        var lines: [String] = []
        while let end = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            let bytes = pending[..<end]
            if !discardingLongLine && bytes.count <= limit {
                lines.append(String(decoding: bytes, as: UTF8.self))
            }
            pending.removeSubrange(...end)
            discardingLongLine = false
        }
        if pending.count > limit {
            pending.removeAll(keepingCapacity: true)
            discardingLongLine = true
        }
        return lines
    }

    mutating func finish() -> String? {
        defer { pending.removeAll(); discardingLongLine = false }
        guard !discardingLongLine, !pending.isEmpty else { return nil }
        return String(decoding: pending, as: UTF8.self)
    }
}

/// Reads only new bytes from explicitly scoped per-config executor logs.
public struct ExecutorLogTail: Sendable {
    private let urls: [URL]
    private var offsets: [URL: UInt64] = [:]

    public init(urls: [URL]) { self.urls = urls }

    public mutating func readAvailable() throws -> [Data] {
        var chunks: [Data] = []
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { handle.closeFile() }
            let size = try handle.seekToEnd()
            let previous = offsets[url, default: 0]
            var offset = previous <= size ? previous : 0
            try handle.seek(toOffset: offset)
            // Bound each poll's work even when generated output is verbose.
            for _ in 0..<4 {
                guard let data = try handle.read(upToCount: 65_536), !data.isEmpty else { break }
                chunks.append(data)
                offset += UInt64(data.count)
            }
            offsets[url] = offset
        }
        return chunks
    }
}
