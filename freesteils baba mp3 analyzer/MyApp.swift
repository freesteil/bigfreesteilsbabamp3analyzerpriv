import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure the app runs strictly in the background with no Dock icon or menu bar
        NSApp.setActivationPolicy(.accessory)
        for window in NSApp.windows {
            window.close()
        }

        // Automatically ensure the Quick Look extension is enabled in PlugInKit
        Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
            process.arguments = [
                "-e", "use",
                "-i", "com.flintschiffer.bigfreesteilsbabamp3analyzer.MP3QuickLookExtension"
            ]
            try? process.run()
        }
    }
}

@main struct MyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            ContentView()
        }
    }
}
