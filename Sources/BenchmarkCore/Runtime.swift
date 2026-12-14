import Foundation
import Darwin

public enum RunMode: String, Sendable {
    case benchmark, enumerate
}

public struct Command: Sendable {
    public let executable: URL
    public let arguments: [String]
    public let workingDirectory: URL

    public init(root: URL, config: BenchmarkConfig, dataDirectory: URL, outputDirectory: URL, mode: RunMode) {
        executable = root.appendingPathComponent("mlperf-mac")
        workingDirectory = root
        arguments = [
            "--config", root.appendingPathComponent(config.id).path,
            "--data-dir", dataDirectory.path,
            "--output-dir", outputDirectory.path,
            "--pause", "false",
            "--prompts", "base",
            "--download_behaviour", "normal"
        ] + (mode == .enumerate ? ["--enumerate-devices"] : [])
    }

    public init(executable: URL, arguments: [String], workingDirectory: URL) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
    }

    public var display: String {
        ([executable.path] + arguments).map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " ")
    }
}

public enum ProcessEvent: Sendable {
    case output(Data)
    case finished(Int32)
    case failed(String)
}

/// One owned child process; output is drained off the UI thread, in order.
public final class CommandSession: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var processGroup: pid_t?
    private var cancelled = false

    public init() {}

    public func events(for command: Command) -> AsyncStream<ProcessEvent> {
        AsyncStream { continuation in
            continuation.onTermination = { [weak self] _ in self?.cancel() }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let child = Process()
                let pipe = Pipe()
                child.executableURL = command.executable
                child.arguments = command.arguments
                child.currentDirectoryURL = command.workingDirectory
                child.standardOutput = pipe
                child.standardError = pipe
                child.standardInput = FileHandle.nullDevice
                lock.lock()
                if cancelled {
                    lock.unlock()
                    continuation.yield(.failed("Operation cancelled before launch."))
                    continuation.finish()
                    return
                }
                do {
                    try child.run()
                    process = child
                    let group = getpgid(child.processIdentifier)
                    processGroup = group == child.processIdentifier ? group : nil
                    lock.unlock()
                } catch {
                    lock.unlock()
                    continuation.yield(.failed(error.localizedDescription))
                    continuation.finish()
                    return
                }
                pipe.fileHandleForWriting.closeFile()
                while true {
                    let data = pipe.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    continuation.yield(.output(data))
                }
                child.waitUntilExit()
                pipe.fileHandleForReading.closeFile()
                lock.lock()
                process = nil
                processGroup = nil
                lock.unlock()
                continuation.yield(.finished(child.terminationStatus))
                continuation.finish()
            }
        }
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let child = process
        let group = processGroup
        if let child, child.isRunning { child.interrupt() }
        lock.unlock()
        guard let child else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in
            lock.lock()
            defer { lock.unlock() }
            if process === child {
                if let group { signalGroup(group, signal: SIGTERM) }
                else if child.isRunning { child.terminate() }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [self] in
            lock.lock()
            defer { lock.unlock() }
            if process === child {
                if let group { signalGroup(group, signal: SIGKILL) }
                else if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            }
        }
    }

    private func signalGroup(_ group: pid_t, signal: Int32) {
        // Descendants can hold the output pipe open after the CLI has exited.
        // Only target the private group created for this owned process.
        if kill(-group, signal) != 0 {
            let code = errno
            if code != ESRCH {
                NSLog("Could not signal MLPerf process group %d: %s", group, strerror(code))
            }
        }
    }
}

public enum ProbeResult: Equatable, Sendable {
    case supported
    case unsupported
    case inconclusive

    public static func parse(output: String, exitCode: Int32) -> ProbeResult {
        guard exitCode == 0 else { return .inconclusive }
        let devices = output.components(separatedBy: .newlines).filter {
            $0.contains("Device ID:") && $0.contains("Device Name:")
        }
        guard !devices.isEmpty else { return .inconclusive }
        return devices.contains { !$0.localizedCaseInsensitiveContains("not supported") } ? .supported : .unsupported
    }
}
