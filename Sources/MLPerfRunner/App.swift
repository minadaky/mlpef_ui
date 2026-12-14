import SwiftUI
import AppKit

@main
struct MLPerfRunnerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onAppear {
                    delegate.model = model
                    NSApp.setActivationPolicy(.regular)
                    NSApp.applicationIconImage = Branding.dockIcon
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 850)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

enum Branding {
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

    static var icon: NSImage {
        guard let url = Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
              let image = NSImage(contentsOf: url) else {
            preconditionFailure("The bundled upstream app icon is missing.")
        }
        return image
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isRunning else { return .terminateNow }
        model.onStopped = { sender.reply(toApplicationShouldTerminate: true) }
        model.stop()
        return .terminateLater
    }
}
