import AppKit
import BenchmarkCore
import Foundation
import Observation

struct RunRecord: Identifiable, Codable {
    let id: String
    let configID: String
    let title: String
    let mode: String
    let started: Date
    var status: String
    var exitCode: Int32?
    let directory: URL

    static func createDirectory(in storage: URL, mode: RunMode, started: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss.SSS"
        let label = mode == .enumerate ? "Platform Base Device Check" : "Platform Base"
        let name = "\(label) - \(formatter.string(from: started))"
        let runs = storage.appendingPathComponent("Runs")
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
        var attempt = 1
        while true {
            let directory = runs.appendingPathComponent(attempt == 1 ? name : "\(name) - \(attempt)")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                return directory
            } catch CocoaError.fileWriteFileExists {
                attempt += 1
            }
        }
    }
}

@MainActor @Observable
final class AppModel {
    let hardware = Hardware.detect()
    let root: URL
    let storage: URL
    var configs: [BenchmarkConfig] = []
    var setupError: String?
    var error: String?
    var isRunning = false
    var isStopping = false
    var status = "Ready when you are"
    var progressDetail: String?
    var progressFraction: Double?
    var progressContext: String?
    var progressWarning: String?
    var console = ""
    var commandText = ""
    var records: [RunRecord] = []
    var probes: [String: ProbeResult] = [:]
    var activeRecordID: String?
    var onStopped: (() -> Void)?
    private var session: CommandSession?
    private var outputBuffer = Data()
    private var progressParser: CLIProgressParser?
    private var activeModelTitle = ""

    init(root: URL? = nil, storage: URL? = nil) {
        let configured = ProcessInfo.processInfo.environment["MLPERF_RUNTIME_DIR"]
            ?? Bundle.main.object(forInfoDictionaryKey: "MLPerfRuntimeDirectory") as? String
        self.root = root ?? URL(fileURLWithPath: configured ?? FileManager.default.currentDirectoryPath + "/.runtime/mlperf-2.5/macos")
        self.storage = storage ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MLPerf Runner")
        reloadCatalog()
        loadHistory()
    }

    var runConfigs: [BenchmarkConfig] { BenchmarkConfig.baseSuite(from: configs, hardware: hardware) }
    var modelsIncluded: [String] { Array(Set(runConfigs.map(\.modelTitle))).sorted() }
    var matchingCount: Int { configs.filter { $0.hardwareMismatch(hardware) == nil }.count }
    var canCheck: Bool {
        !isRunning && setupError == nil && !runConfigs.isEmpty
    }
    var canRun: Bool {
        canCheck && runConfigs.allSatisfy { probes[$0.id] != .unsupported }
    }

    func reloadCatalog() {
        guard !isRunning else { return }
        do {
            configs = try Catalog(root: root).configs
            setupError = nil
            probes = [:]
        } catch {
            configs = []
            setupError = "Runtime not ready: \(error.localizedDescription)"
        }
    }

    func reason(for config: BenchmarkConfig) -> String {
        if let mismatch = config.hardwareMismatch(hardware) { return mismatch }
        switch probes[config.id] {
        case .supported: return "Runtime detected a supported device. Model memory fit is not guaranteed."
        case .unsupported: return "The execution provider reports no supported device."
        case .inconclusive: return "Device check was inconclusive. Open the activity log for details."
        case nil: return "Matches this Mac. Check the device to verify execution-provider support."
        }
    }

    func start(_ mode: RunMode) {
        guard mode == .enumerate ? canCheck : canRun else { return }
        let queue = runConfigs
        let id = UUID().uuidString
        let started = Date()
        let directory: URL
        let dataDirectory = storage.appendingPathComponent("Cache")
        let log: FileHandle
        do {
            directory = try RunRecord.createDirectory(in: storage, mode: mode, started: started)
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            let logURL = directory.appendingPathComponent("console.log")
            try Data().write(to: logURL)
            log = try FileHandle(forWritingTo: logURL)
            let record = RunRecord(
                id: id, configID: queue.map(\.id).joined(separator: "\n"), title: "Base benchmark", mode: mode.rawValue,
                started: started, status: "Running", directory: directory
            )
            try save(record)
            records.insert(record, at: 0)
        } catch {
            self.error = "Could not create run files: \(error.localizedDescription)"
            return
        }
        activeRecordID = id
        if mode == .enumerate {
            for config in queue { probes[config.id] = nil }
        }
        isRunning = true
        isStopping = false
        outputBuffer = Data()
        console = ""
        commandText = ""
        progressDetail = nil
        progressFraction = nil
        progressWarning = nil
        Task {
            var result = mode == .enumerate ? "Devices verified" : "Completed"
            var suiteExit: Int32? = 0
            for (index, config) in queue.enumerated() {
                if isStopping { result = "Cancelled"; suiteExit = nil; break }
                let configDirectory = directory.appendingPathComponent("config-\(index + 1)")
                let configLog: FileHandle
                let logURL = configDirectory.appendingPathComponent("console.log")
                let command = Command(
                    root: root, config: config, dataDirectory: dataDirectory,
                    outputDirectory: configDirectory, mode: mode
                )
                do {
                    try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
                    try Data().write(to: logURL)
                    configLog = try FileHandle(forWritingTo: logURL)
                    try appendOutput(Data("\n--- \(index + 1)/\(queue.count): \(config.id) ---\n\(command.display)\n".utf8), to: [log])
                } catch {
                    self.error = "Could not create configuration output: \(error.localizedDescription)"
                    result = "Output write failed"
                    suiteExit = nil
                    break
                }
                commandText = command.display
                activeModelTitle = config.modelTitle
                progressParser = CLIProgressParser()
                progressDetail = nil
                progressFraction = nil
                progressContext = "Config \(index + 1)/\(queue.count) · \(config.workload)"
                status = "\(mode == .enumerate ? "Checking device support for" : "Starting") \(config.modelTitle)"
                let child = CommandSession()
                session = child
                let executorWatcher = Task {
                    if mode == .benchmark {
                        let urls = config.scenarios.map {
                            configDirectory.appendingPathComponent(
                                $0.lowercased().replacingOccurrences(of: ".", with: "_") + "_executor.log"
                            )
                        }
                        await watchExecutorProgress(urls: urls)
                    }
                }
                var configExit: Int32?
                var launchFailure: String?
                var logFailure: String?
                for await event in child.events(for: command) {
                    switch event {
                    case .output(let data):
                        if logFailure == nil {
                            do {
                                try appendOutput(data, to: [log, configLog])
                                progressParser?.receive(data)
                                updateCuratedProgress()
                            }
                            catch {
                                logFailure = error.localizedDescription
                                self.error = "Could not persist the run log: \(error.localizedDescription)"
                                stop()
                            }
                        }
                    case .failed(let message): launchFailure = message
                    case .finished(let code): configExit = code
                    }
                }
                progressParser?.finish(source: .console)
                executorWatcher.cancel()
                await executorWatcher.value
                do { try configLog.close() }
                catch {
                    logFailure = error.localizedDescription
                    self.error = "Could not close the configuration log: \(error.localizedDescription)"
                }
                if logFailure != nil {
                    result = "Log write failed"; suiteExit = nil; break
                }
                if isStopping {
                    result = "Cancelled"; suiteExit = configExit; break
                }
                if let launchFailure {
                    error = "Could not launch MLPerf Client: \(launchFailure)"
                    result = "Launch failed"; suiteExit = nil; break
                }
                guard let configExit, configExit == 0 else {
                    if mode == .enumerate { probes[config.id] = .inconclusive }
                    suiteExit = configExit
                    result = configExit.map { "Failed (exit \($0))" } ?? "Missing exit status"
                    error = "\(config.modelTitle) · \(config.workload): \(result). The remaining configs were not run. See the activity log."
                    break
                }
                if mode == .enumerate {
                    do {
                        let output = try String(contentsOf: logURL, encoding: .utf8)
                        probes[config.id] = ProbeResult.parse(output: output, exitCode: configExit)
                    } catch {
                        probes[config.id] = .inconclusive
                        self.error = "Could not read device-check output: \(error.localizedDescription)"
                    }
                }
            }
            if mode == .enumerate && result == "Devices verified" {
                if queue.contains(where: { probes[$0.id] == .unsupported }) { result = "Device unsupported" }
                else if queue.contains(where: { probes[$0.id] != .supported }) { result = "Check inconclusive" }
            }
            do { try log.close() }
            catch {
                self.error = "Could not close the run log: \(error.localizedDescription)"
                result = "Log write failed"
                suiteExit = nil
            }
            finish(id: id, status: result, exitCode: suiteExit)
            isRunning = false
            isStopping = false
            session = nil
            let callback = onStopped
            onStopped = nil
            callback?()
        }
    }

    private func appendOutput(_ data: Data, to logs: [FileHandle]) throws {
        for log in logs { try log.write(contentsOf: data) }
        outputBuffer.append(data)
        if outputBuffer.count > 160_000 { outputBuffer = Data(outputBuffer.suffix(128_000)) }
        console = String(decoding: outputBuffer, as: UTF8.self)
    }

    private func updateCuratedProgress() {
        guard !isStopping, let progress = progressParser?.progress else { return }
        status = progress.title(model: activeModelTitle)
        progressDetail = progress.detail
        progressFraction = progress.fraction
    }

    private func watchExecutorProgress(urls: [URL]) async {
        var tail = ExecutorLogTail(urls: urls)
        func readProgress() throws -> Bool {
            let chunks = try tail.readAvailable()
            for chunk in chunks { progressParser?.receive(chunk, source: .executor) }
            updateCuratedProgress()
            return !chunks.isEmpty
        }
        do {
            while !Task.isCancelled {
                _ = try readProgress()
                do { try await Task.sleep(for: .milliseconds(300)) }
                catch is CancellationError { break }
            }
            // Read the final records after the process closes its log.
            while try readProgress() {}
            progressParser?.finish(source: .executor)
            updateCuratedProgress()
        } catch {
            progressWarning = "Detailed executor progress could not be read: \(error.localizedDescription)"
        }
    }

    func stop() {
        guard isRunning else { return }
        isStopping = true
        status = "Stopping MLPerf Client..."
        progressDetail = "Waiting for the client to stop."
        progressFraction = nil
        session?.cancel()
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func save(_ record: RunRecord) throws {
        try JSONEncoder().encode(record).write(to: record.directory.appendingPathComponent("run.json"), options: .atomic)
    }

    private func finish(id: String, status: String, exitCode: Int32?) {
        self.status = status
        progressDetail = nil
        progressFraction = nil
        progressContext = nil
        progressParser = nil
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            error = "Run metadata was lost for \(id). Output is still in the Runs folder."
            return
        }
        records[index].status = status
        records[index].exitCode = exitCode
        do { try save(records[index]) }
        catch { self.error = "Could not save run status: \(error.localizedDescription)" }
    }

    private func loadHistory() {
        let directory = storage.appendingPathComponent("Runs")
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        do {
            let folders = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            )
            var failures: [String] = []
            for folder in folders {
                do {
                    guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
                    let metadata = folder.appendingPathComponent("run.json")
                    guard FileManager.default.fileExists(atPath: metadata.path) else { continue }
                    var record = try JSONDecoder().decode(RunRecord.self, from: Data(contentsOf: metadata))
                    if record.status == "Running" {
                        record.status = "Interrupted"
                        try save(record)
                    }
                    records.append(record)
                } catch {
                    failures.append("\(folder.lastPathComponent): \(error.localizedDescription)")
                }
            }
            records.sort { $0.started > $1.started }
            if !failures.isEmpty {
                self.error = "Could not load all run history:\n" + failures.joined(separator: "\n")
            }
        } catch {
            self.error = "Could not load all run history: \(error.localizedDescription)"
        }
    }
}
