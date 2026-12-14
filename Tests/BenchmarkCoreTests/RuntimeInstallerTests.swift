import CryptoKit
import Foundation
import Testing
@testable import BenchmarkCore

private struct InstallFixture {
    let directory: URL
    let archive: URL
    let config: Data
    let configID = "llm/qwen3/macOS_MLX_GPU.json"
    let revision = String(repeating: "a", count: 40)

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("MLPerfInstall-\(UUID().uuidString)")
        archive = directory.appendingPathComponent("release.zip")
        config = Data("""
        {"SystemConfig":{"Comment":"Packaged fixture"},"Scenarios":[
        {"Name":"qwen3","Models":[{"ModelName":"Qwen3"}],"ExecutionProviders":[{"Name":"MLX"}]}]}
        """.utf8)
        let root = directory.appendingPathComponent("source")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(configID).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try config.write(to: root.appendingPathComponent(configID))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: root.appendingPathComponent("mlperf-mac"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", root.path, archive.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    func manifest(checksum: String? = nil) throws -> RuntimeManifest {
        try JSONDecoder().decode(RuntimeManifest.self, from: JSONSerialization.data(withJSONObject: [
            "version": "2.5", "catalogRevision": revision, "catalogPrefix": "data/configs/vendors_default/",
            "assets": ["macos": [
                "url": "https://github.com/mlcommons/mlperf_client/releases/download/v2.5/fixture.zip",
                "sha256": try checksum ?? RuntimeInstaller.sha256(of: archive)
            ]]
        ]))
    }

    func download(_ url: URL, _ target: URL, corruptCatalog: Bool = false) throws {
        switch url.host {
        case "github.com": try FileManager.default.copyItem(at: archive, to: target)
        case "api.github.com":
            var blob = Data("blob \(config.count)\0".utf8)
            blob.append(config)
            let sha = Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            try JSONSerialization.data(withJSONObject: [
                "truncated": false, "tree": [[
                    "path": "data/configs/vendors_default/\(configID)", "type": "blob",
                    "sha": corruptCatalog ? String(repeating: "0", count: 40) : sha
                ]]
            ]).write(to: target)
        case "raw.githubusercontent.com": try config.write(to: target)
        default: throw RuntimeInstallError.message("Unexpected fixture URL")
        }
    }

    func cleanup() {
        do { try FileManager.default.removeItem(at: directory) }
        catch { Issue.record(error) }
    }
}

@Test func installerPublishesOnlyAValidatedRuntimeAndPreservesExistingInstallation() async throws {
    let fixture = try InstallFixture()
    defer { fixture.cleanup() }
    let destination = fixture.directory.appendingPathComponent("shared/2.5/macos")
    let installer = RuntimeInstaller(manifest: try fixture.manifest()) { url, target in
        try fixture.download(url, target)
    }
    try await installer.install(at: destination) { _ in }
    let catalog = try Catalog(root: destination)
    #expect(catalog.installation.catalogRevision == fixture.revision)
    #expect(catalog.configs.count == 1)
    #expect(catalog.configs.first?.comment == "Packaged fixture")
    #expect(catalog.configs.first?.isPackaged == true)
    let original = try Data(contentsOf: destination.appendingPathComponent("installation.json"))
    await #expect(throws: RuntimeInstallError.self) {
        try await installer.install(at: destination) { _ in }
    }
    #expect(try Data(contentsOf: destination.appendingPathComponent("installation.json")) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
        .filter { $0.hasPrefix(".install-") }.isEmpty)
}

@Test func checksumMismatchAndCatalogMismatchLeaveNoRuntimeOrStagingFolder() async throws {
    let fixture = try InstallFixture()
    defer { fixture.cleanup() }
    for corruptArchive in [true, false] {
        let destination = fixture.directory.appendingPathComponent("failure-\(corruptArchive)/macos")
        let installer = RuntimeInstaller(manifest: try fixture.manifest(
            checksum: corruptArchive ? String(repeating: "0", count: 64) : nil
        )) { url, target in
            try fixture.download(url, target, corruptCatalog: !corruptArchive)
        }
        await #expect(throws: RuntimeInstallError.self) {
            try await installer.install(at: destination) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
            .filter { $0.hasPrefix(".install-") }.isEmpty)
    }
}

@Test func cancellingAnInstallCleansStagingAndAllowsRetry() async throws {
    let fixture = try InstallFixture()
    defer { fixture.cleanup() }
    let destination = fixture.directory.appendingPathComponent("cancel/macos")
    let manifest = try fixture.manifest()
    let cancelled = RuntimeInstaller(manifest: manifest) { _, _ in throw CancellationError() }
    await #expect(throws: CancellationError.self) {
        try await cancelled.install(at: destination) { _ in }
    }
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    let retry = RuntimeInstaller(manifest: manifest) { url, target in try fixture.download(url, target) }
    try await retry.install(at: destination) { _ in }
    #expect(try Catalog(root: destination).configs.count == 1)
}

@Test(arguments: ["../escape", "/absolute", "a/../b", "a\\b", "a//b", "a\nb", "."])
func installerRejectsUnsafeRelativePaths(_ path: String) {
    #expect(!RuntimeInstaller.safeRelativePath(path))
}
