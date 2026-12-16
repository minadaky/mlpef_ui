import AppKit
import BenchmarkCore
import Darwin
import Foundation
import Observation

private enum RunHistoryError: LocalizedError {
    case activeRun
    case unsafeDirectory
    case changedMetadata

    var errorDescription: String? {
        switch self {
        case .activeRun: return "This run is still active in another window or app."
        case .unsafeDirectory: return "Refusing to delete a folder outside this app's run history or a symbolic link."
        case .changedMetadata: return "Run metadata changed or the run is still active. Reload the app before deleting it."
        }
    }
}

private final class RunDirectoryLock {
    private var descriptor: Int32

    init(directory: URL) throws {
        let descriptor = open(directory.appendingPathComponent(".run.lock").path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { throw RunHistoryError.activeRun }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.descriptor = descriptor
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

struct RunRecord: Identifiable, Codable {
    let id: String
    let configID: String
    let title: String
    let mode: String
    let started: Date
    var status: String
    var exitCode: Int32?
    var directory: URL

    static func createDirectory(in storage: URL, mode: RunMode, started: Date, label: String? = nil) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss.SSS"
        let label = label ?? (mode == .enumerate ? "Platform Base Device Check" : "Platform Base")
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
    let runtimeManifest: RuntimeManifest?
    private let runtimeManifestError: String?
    var isInstalling = false
    var installationMessage = ""
    var installationFraction: Double?
    var installationError: String?
    @ObservationIgnored private var installationTask: Task<Void, Never>?
    private var didPrepareRuntime = false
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
    var metricsExpanded = false {
        didSet { updateUtilizationSampling() }
    }
    private(set) var utilization: HostMetrics?
    private(set) var runStartedAt: ContinuousClock.Instant?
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
    @ObservationIgnored private var metricsTask: Task<Void, Never>?

    init(root: URL? = nil, storage: URL? = nil) {
        self.storage = storage ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MLPerf Runner")
        do {
            guard let url = Bundle.module.url(forResource: "runtime", withExtension: "json") else {
                throw RuntimeInstallError.message("The bundled runtime manifest is missing.")
            }
            let manifest = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: url))
            try manifest.validate()
            runtimeManifest = manifest
            runtimeManifestError = nil
        } catch {
            runtimeManifest = nil
            runtimeManifestError = error.localizedDescription
        }
        let configured = ProcessInfo.processInfo.environment["MLPERF_RUNTIME_DIR"]
        self.root = root ?? configured.map { URL(fileURLWithPath: $0) }
            ?? RuntimeInstaller.sharedDirectory(storage: self.storage, version: runtimeManifest?.version ?? "2.5")
        reloadCatalog()
        loadHistory()
    }

    var runConfigs: [BenchmarkConfig] { BenchmarkConfig.baseSuite(from: configs, hardware: hardware) }
    var modelsIncluded: [String] { Array(Set(runConfigs.map(\.modelTitle))).sorted() }
    var matchingCount: Int { configs.filter { $0.hardwareMismatch(hardware) == nil }.count }
    var canCheck: Bool {
        !isRunning && !isInstalling && setupError == nil && !runConfigs.isEmpty
    }
    var canRun: Bool {
        canCheck && runConfigs.allSatisfy { probes[$0.id] != .unsupported }
    }
    func canRun(_ config: BenchmarkConfig) -> Bool {
        !isRunning && !isInstalling && setupError == nil
            && configs.contains { $0.id == config.id && $0.isPackaged && $0.hardwareMismatch(hardware) == nil }
            && probes[config.id] != .unsupported
    }
    var usesSharedRuntime: Bool {
        root.standardizedFileURL == RuntimeInstaller.sharedDirectory(
            storage: storage, version: runtimeManifest?.version ?? "2.5"
        ).standardizedFileURL
    }
    var canInstall: Bool {
        !isInstalling && !isRunning && runtimeManifest != nil && usesSharedRuntime
            && hardware.architecture == "arm64"
            && !FileManager.default.fileExists(atPath: root.path)
    }

    func prepareRuntime() {
        guard !didPrepareRuntime else { return }
        didPrepareRuntime = true
        if setupError != nil { installRuntime() }
    }

    func installRuntime() {
        guard canInstall, let runtimeManifest else { return }
        isInstalling = true
        installationError = nil
        installationMessage = "Preparing download..."
        installationFraction = nil
        installationTask = Task {
            do {
                try Task.checkCancellation()
                try await RuntimeInstaller(manifest: runtimeManifest).install(at: root) { update in
                    await MainActor.run {
                        self.installationMessage = update.message
                        self.installationFraction = update.fraction
                    }
                }
                isInstalling = false
                reloadCatalog()
                status = setupError == nil ? "MLPerf Client installed. Ready when you are." : "Runtime validation failed"
            } catch is CancellationError {
                isInstalling = false
                installationMessage = "Installation cancelled. No incomplete runtime was installed."
                installationFraction = nil
            } catch {
                isInstalling = false
                installationError = error.localizedDescription
                installationMessage = "Installation failed."
                installationFraction = nil
            }
            installationTask = nil
            onStopped?()
        }
    }

    func cancelInstallation() {
        installationMessage = "Cancelling installation..."
        installationTask?.cancel()
    }

    func reloadCatalog() {
        guard !isRunning && !isInstalling else { return }
        if let runtimeManifestError {
            configs = []
            setupError = runtimeManifestError
            return
        }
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

    func start(_ mode: RunMode, config selectedConfig: BenchmarkConfig? = nil) {
        let queue: [BenchmarkConfig]
        let title: String
        let directoryLabel: String?
        if let selectedConfig {
            guard mode == .benchmark, canRun(selectedConfig),
                  let config = configs.first(where: { $0.id == selectedConfig.id }) else {
                error = "This config cannot run. Choose a hardware-matching config included in the installed release, with no other run or installation in progress."
                return
            }
            queue = [config]
            title = "\(config.modelTitle) · \(config.workload) · \(config.providerTitle)"
            directoryLabel = (config.id as NSString).deletingPathExtension.replacingOccurrences(of: "/", with: " - ")
        } else {
            guard mode == .enumerate ? canCheck : canRun else { return }
            queue = runConfigs
            title = "Platform benchmark"
            directoryLabel = nil
        }
        let id = UUID().uuidString
        let started = Date()
        let startedAt = ContinuousClock.now
        let directory: URL
        let runLock: RunDirectoryLock
        let dataDirectory = storage.appendingPathComponent("Cache")
        let log: FileHandle
        do {
            directory = try RunRecord.createDirectory(
                in: storage, mode: mode, started: started,
                label: directoryLabel
            )
            runLock = try RunDirectoryLock(directory: directory)
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            let logURL = directory.appendingPathComponent("console.log")
            try Data().write(to: logURL)
            log = try FileHandle(forWritingTo: logURL)
            let record = RunRecord(
                id: id, configID: queue.map(\.id).joined(separator: "\n"), title: title, mode: mode.rawValue,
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
        runStartedAt = startedAt
        if mode == .benchmark { metricsExpanded = true }
        Task {
            defer { runLock.release() }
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
            runStartedAt = nil
            isRunning = false
            isStopping = false
            session = nil
            let callback = onStopped
            onStopped = nil
            callback?()
        }
    }

    private func updateUtilizationSampling() {
        guard metricsExpanded else {
            metricsTask?.cancel()
            metricsTask = nil
            utilization = nil
            return
        }
        guard metricsTask == nil else { return }
        let sampler = HostMetricsSampler()
        metricsTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let host = try await sampler.sample()
                    guard !Task.isCancelled, self != nil else { return }
                    self?.utilization = host
                    try await Task.sleep(for: .seconds(1))
                }
            } catch {
                // The panel was collapsed.
            }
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

    func canDelete(_ record: RunRecord) -> Bool {
        guard let current = records.first(where: { $0.id == record.id }) else { return false }
        return current.status != "Running" && !(isRunning && activeRecordID == current.id)
    }

    func deleteRun(_ record: RunRecord) {
        guard canDelete(record), let current = records.first(where: { $0.id == record.id }) else {
            error = "Cannot delete an active or unavailable run."
            return
        }
        do {
            let runs = storage.appendingPathComponent("Runs").resolvingSymlinksInPath().standardizedFileURL
            let directory = current.directory.resolvingSymlinksInPath().standardizedFileURL
            guard directory.deletingLastPathComponent().path == runs.path,
                  try current.directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw RunHistoryError.unsafeDirectory
            }
            let runLock = try RunDirectoryLock(directory: directory)
            defer { runLock.release() }
            let saved = try JSONDecoder().decode(
                RunRecord.self, from: Data(contentsOf: directory.appendingPathComponent("run.json"))
            )
            guard saved.id == current.id, saved.status != "Running" else {
                throw RunHistoryError.changedMetadata
            }
            try FileManager.default.removeItem(at: directory)
            records.removeAll { $0.id == current.id }
            if activeRecordID == current.id { activeRecordID = nil }
        } catch {
            self.error = "Could not delete run: \(error.localizedDescription)"
        }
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
                    record.directory = directory.appendingPathComponent(folder.lastPathComponent, isDirectory: false)
                    if record.status == "Running" {
                        do {
                            let runLock = try RunDirectoryLock(directory: record.directory)
                            defer { runLock.release() }
                            record.status = "Interrupted"
                            try save(record)
                        } catch RunHistoryError.activeRun {
                            // Another window still owns this run.
                        }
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
