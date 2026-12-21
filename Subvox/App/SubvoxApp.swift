import AppKit
import SwiftUI

@main
struct SubvoxApp: App {
    @State private var model = AppModel()

    init() {
        if CLIRunner.handleArgumentsIfNeeded() {
            exit(0)
        }
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("Subvox") {
            ContentView()
                .environment(model)
                .frame(minWidth: 560, minHeight: 540)
                .task {
                    model.start()
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.shutdown()
                }
        }
        .defaultSize(width: 680, height: 680)
        .windowResizability(.contentMinSize)
    }
}
