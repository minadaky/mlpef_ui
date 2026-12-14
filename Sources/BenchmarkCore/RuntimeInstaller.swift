import CryptoKit
import Darwin
import Foundation

public struct RuntimeManifest: Decodable, Sendable {
    public struct Asset: Decodable, Sendable {
        public let url: URL
        public let sha256: String
    }
    public let version: String
    public let catalogRevision: String
    public let catalogPrefix: String
    public let assets: [String: Asset]

    public func validate() throws {
        guard version == "2.5", catalogRevision.count == 40,
              catalogRevision.allSatisfy(\.isHexDigit),
              RuntimeInstaller.safeRelativePath(String(catalogPrefix.dropLast())),
              catalogPrefix.hasSuffix("/"),
              let asset = assets["macos"], asset.sha256.count == 64,
              asset.sha256.allSatisfy(\.isHexDigit),
              asset.url.scheme == "https", asset.url.host == "github.com",
              asset.url.path.hasPrefix("/mlcommons/mlperf_client/releases/download/v\(version)/"),
              asset.url.pathExtension == "zip" else {
            throw RuntimeInstallError.message("The bundled runtime manifest is invalid.")
        }
    }
}

public struct RuntimeInstallProgress: Sendable {
    public let message: String
    public let fraction: Double?
}

public enum RuntimeInstallError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

public struct RuntimeInstaller: Sendable {
    public let manifest: RuntimeManifest
    private let download: @Sendable (URL, URL) async throws -> Void

    public init(manifest: RuntimeManifest) {
        self.init(manifest: manifest, download: Self.download)
    }

    init(manifest: RuntimeManifest, download: @escaping @Sendable (URL, URL) async throws -> Void) {
        self.manifest = manifest
        self.download = download
    }

    public static func sharedDirectory(storage: URL, version: String) -> URL {
        storage.appendingPathComponent("Runtime/\(version)/macos", isDirectory: true)
    }

    static func safeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\")
            && !path.contains("\n") && !path.contains("\r")
            && path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    public func install(
        at destination: URL,
        progress: @escaping @Sendable (RuntimeInstallProgress) async -> Void
    ) async throws {
        try manifest.validate()
        guard let asset = manifest.assets["macos"] else {
            throw RuntimeInstallError.message("No Mac release is configured.")
        }
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let lock = open(parent.appendingPathComponent(".macos-install.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw RuntimeInstallError.message("Another app is installing this runtime. Wait, then choose Reload.")
        }
        defer { flock(lock, LOCK_UN) }
        guard !fm.fileExists(atPath: destination.path) else {
            throw RuntimeInstallError.message("A runtime folder already exists. Choose Reload; if damaged, move that exact folder aside before retrying.")
        }
        let stage = parent.appendingPathComponent(".install-\(UUID().uuidString)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        do {
            let archive = stage.appendingPathComponent("release.zip")
            await progress(.init(message: "Downloading MLPerf Client \(manifest.version)...", fraction: nil))
            try await download(asset.url, archive)
            try Task.checkCancellation()
            await progress(.init(message: "Verifying release SHA-256...", fraction: nil))
            guard try Self.sha256(of: archive) == asset.sha256.lowercased() else {
                throw RuntimeInstallError.message("Release SHA-256 does not match the pinned checksum. Nothing was installed.")
            }
            let listing = try await Self.tool("/usr/bin/unzip", ["-Z1", archive.path], directory: stage)
            guard listing.split(separator: "\n").allSatisfy({
                Self.safeRelativePath($0.hasSuffix("/") ? String($0.dropLast()) : String($0))
            }) else {
                throw RuntimeInstallError.message("The release contains an unsafe archive path.")
            }
            let runtime = stage.appendingPathComponent("runtime")
            await progress(.init(message: "Unpacking verified client...", fraction: nil))
            _ = try await Self.tool("/usr/bin/ditto", ["-x", "-k", archive.path, runtime.path], directory: stage)
            try Task.checkCancellation()
            let executable = runtime.appendingPathComponent("mlperf-mac")
            guard fm.fileExists(atPath: executable.path) else {
                throw RuntimeInstallError.message("The release is missing mlperf-mac.")
            }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let packaged = try Self.configFiles(in: runtime).sorted()
            guard !packaged.isEmpty else {
                throw RuntimeInstallError.message("The release contains no runnable configurations.")
            }
            await progress(.init(message: "Fetching pinned configuration catalog...", fraction: nil))
            let treeFile = stage.appendingPathComponent("tree.json")
            let treeURL = URL(string: "https://api.github.com/repos/mlcommons/mlperf_client/git/trees/\(manifest.catalogRevision)?recursive=1")!
            try await download(treeURL, treeFile)
            let tree = try JSONDecoder().decode(Tree.self, from: Data(contentsOf: treeFile))
            guard !tree.truncated else { throw RuntimeInstallError.message("GitHub returned an incomplete catalog.") }
            let entries = tree.tree.filter {
                $0.type == "blob" && $0.path.hasPrefix(manifest.catalogPrefix) && $0.path.hasSuffix(".json")
            }
            guard !entries.isEmpty else { throw RuntimeInstallError.message("The pinned catalog is empty.") }
            let catalog = runtime.appendingPathComponent("catalog")
            try fm.createDirectory(at: catalog, withIntermediateDirectories: true)
            try await withThrowingTaskGroup(of: Void.self) { group in
                var next = 0
                func enqueue(_ entry: Tree.Entry) {
                    group.addTask {
                        try Task.checkCancellation()
                        let relative = String(entry.path.dropFirst(manifest.catalogPrefix.count))
                        guard Self.safeRelativePath(relative) else {
                            throw RuntimeInstallError.message("Unsafe catalog path: \(entry.path)")
                        }
                        let target = catalog.appendingPathComponent(relative)
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let url = URL(string: "https://raw.githubusercontent.com/mlcommons/mlperf_client/\(manifest.catalogRevision)/")!
                            .appendingPathComponent(entry.path)
                        try await download(url, target)
                        let content = try Data(contentsOf: target)
                        var blob = Data("blob \(content.count)\0".utf8)
                        blob.append(content)
                        guard Self.hex(Insecure.SHA1.hash(data: blob)) == entry.sha else {
                            throw RuntimeInstallError.message("Catalog integrity check failed: \(relative)")
                        }
                        _ = try JSONSerialization.jsonObject(with: content)
                    }
                }
                for entry in entries.prefix(8) { enqueue(entry); next += 1 }
                var completed = 0
                while try await group.next() != nil {
                    completed += 1
                    await progress(.init(
                        message: "Verified \(completed) of \(entries.count) configurations",
                        fraction: Double(completed) / Double(entries.count)
                    ))
                    if next < entries.count { enqueue(entries[next]); next += 1 }
                }
            }
            for relative in packaged {
                let target = catalog.appendingPathComponent(relative)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.copyItem(at: runtime.appendingPathComponent(relative), to: target)
            }
            let metadata = Metadata(
                version: manifest.version, platform: "macos", catalogRevision: manifest.catalogRevision,
                packagedConfigs: packaged, asset: asset.url.absoluteString, sha256: asset.sha256
            )
            try JSONEncoder().encode(metadata).write(to: runtime.appendingPathComponent("installation.json"))
            await progress(.init(message: "Validating installation...", fraction: nil))
            _ = try Catalog(root: runtime)
            try Task.checkCancellation()
            try fm.moveItem(at: runtime, to: destination)
        } catch {
            do { try fm.removeItem(at: stage) }
            catch let cleanupError {
                throw RuntimeInstallError.message("Installation failed: \(error.localizedDescription). Could not remove staging folder \(stage.path): \(cleanupError.localizedDescription)")
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        do { try fm.removeItem(at: stage) }
        catch {
            throw RuntimeInstallError.message("Runtime installed, but staging cleanup failed at \(stage.path): \(error.localizedDescription). Choose Reload.")
        }
        await progress(.init(message: "MLPerf Client installed. No model weights downloaded.", fraction: 1))
    }

    private struct Tree: Decodable {
        struct Entry: Decodable, Sendable {
            let path: String
            let type: String
            let sha: String
        }
        let truncated: Bool
        let tree: [Entry]
    }

    private struct Metadata: Encodable {
        let version: String
        let platform: String
        let catalogRevision: String
        let packagedConfigs: [String]
        let asset: String
        let sha256: String
    }

    private static func download(_ url: URL, to target: URL) async throws {
        var request = URLRequest(url: url)
        request.setValue("MLPerfRunner", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 120
        let (file, response) = try await URLSession.shared.download(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw RuntimeInstallError.message("Download failed for \(url.lastPathComponent) (HTTP \((response as? HTTPURLResponse)?.statusCode.description ?? "unknown")).")
        }
        try FileManager.default.moveItem(at: file, to: target)
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { handle.closeFile() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hex(hash.finalize())
    }

    private static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func configFiles(in runtime: URL) throws -> [String] {
        func walk(_ directory: URL, prefix: String = "") throws -> [String] {
            try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ).flatMap { file -> [String] in
                let relative = prefix + file.lastPathComponent
                if try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    return try walk(file, prefix: relative + "/")
                }
                return file.pathExtension == "json" ? [relative] : []
            }
        }
        return try walk(runtime).filter {
            ["llm", "agentic", "image-gen", "vlm"].contains($0.split(separator: "/").first.map(String.init) ?? "")
        }
    }

    private static func tool(_ path: String, _ arguments: [String], directory: URL) async throws -> String {
        let session = CommandSession()
        let worker = Task.detached {
            var output = ""
            var exitCode: Int32?
            for await event in session.events(for: Command(
                executable: URL(fileURLWithPath: path), arguments: arguments, workingDirectory: directory
            )) {
                switch event {
                case .output(let data): output += String(decoding: data, as: UTF8.self)
                case .finished(let code): exitCode = code
                case .failed(let error): throw RuntimeInstallError.message(error)
                }
            }
            guard exitCode == 0 else {
                throw RuntimeInstallError.message("\(URL(fileURLWithPath: path).lastPathComponent) failed: \(output)")
            }
            return output
        }
        let output = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { session.cancel() }
        try Task.checkCancellation()
        return output
    }
}
