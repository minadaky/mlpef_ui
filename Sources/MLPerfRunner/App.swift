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
                    NSApp.applicationIconImage = Branding.icon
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
