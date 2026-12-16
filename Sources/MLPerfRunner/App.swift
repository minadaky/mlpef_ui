import SwiftUI
import AppKit
import OSLog

@main
struct MLPerfRunnerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onAppear {
                    delegate.model = model
                    model.prepareRuntime()
                    NSApp.setActivationPolicy(.regular)
                    NSApp.applicationIconImage = Branding.dockIcon
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 850)
        .commands {
            RunnerCommands()
        }
        Window("About MLPerf Runner", id: "about") {
            AboutView(model: model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}

private struct RunnerCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .appInfo) {
            Button("About MLPerf Runner") { openWindow(id: "about") }
        }
        CommandGroup(replacing: .help) {
            Button("About MLPerf Runner") { openWindow(id: "about") }
        }
    }
}

private struct AboutView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: Branding.icon).resizable().frame(width: 64, height: 64)
            Text("MLPerf Runner").font(.title2.bold())
            Text("Mac prototype · MLPerf Client 2.5")
                .font(.callout).foregroundStyle(.secondary)
            Text("An independent frontend for the official MLPerf Client. Not an official MLCommons application or a claim of submission-compliant results.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("View licenses") { model.reveal(model.root.appendingPathComponent("EULA")) }
                .disabled(model.setupError != nil)
            if model.setupError != nil {
                Text("MLPerf Client must be ready to view its bundled licenses.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(32)
        .frame(width: 400)
    }
}

@MainActor
enum Branding {
    private static let logger = Logger(subsystem: "org.mlperf.runner.prototype", category: "Branding")

    @MainActor static let dockIcon: NSImage = {
        let size = 1024
        let bounds = NSRect(x: 0, y: 0, width: size, height: size)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            preconditionFailure("Could not render the Dock icon.")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.clear(bounds)
        context.imageInterpolation = .high
        // Rasterize the native composition; passing its IconRef directly loses detail in the Dock.
        if Bundle.main.bundleURL.pathExtension == "app" {
            NSWorkspace.shared.icon(forFile: Bundle.main.bundleURL.path).draw(in: bounds)
        } else {
            icon.draw(in: bounds.insetBy(dx: bounds.width * 0.1, dy: bounds.height * 0.1))
        }
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        return image
    }()

    static let icon = loadIcon(from: [
        Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
        Bundle.module.url(forResource: "AppIcon", withExtension: "icns")
    ].compactMap { $0 })

    static func loadIcon(from urls: [URL]) -> NSImage {
        for url in urls {
            if let image = NSImage(contentsOf: url) {
                return image
            }
        }
        logger.error("The bundled upstream app icon is missing or unreadable; using the application icon.")
        return NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isRunning || model.isInstalling else { return .terminateNow }
        model.onStopped = { sender.reply(toApplicationShouldTerminate: true) }
        if model.isInstalling { model.cancelInstallation() }
        else { model.stop() }
        return .terminateLater
    }
}
