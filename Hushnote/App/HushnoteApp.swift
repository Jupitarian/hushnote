import AppKit
import SwiftUI

@main
struct HushnoteApp: App {
    @State private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    init() {
        if CLIRunner.handleArgumentsIfNeeded() {
            exit(0)
        }
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        @Bindable var bindableModel = model

        WindowGroup("Hushnote", id: "main") {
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

        MenuBarExtra("Hushnote", systemImage: model.isListening ? "waveform.circle.fill" : "waveform.circle") {
            Text(model.isListening ? "Listening…" : "Ready · Hold or tap Right ⌥")
            Divider()

            Button(model.isListening ? "Stop Dictation" : "Start Dictation") {
                Task { await model.toggleDictationFromMenuBar() }
            }

            Toggle("Auto-Paste into Active App", isOn: $bindableModel.autoPasteEnabled)

            if !model.transcript.isEmpty || !model.lastDictatedText.isEmpty {
                Button("Copy Last Transcript") {
                    model.copyTranscript()
                }
            }

            Divider()

            Button("Open Hushnote Window") {
                openWindow(id: "main")
                NSApplication.shared.activate(ignoringOtherApps: true)
            }

            if !model.hotkey.isAccessibilityTrusted {
                Button("Enable Accessibility…") {
                    model.hotkey.requestAccessibilityPermission()
                }
            }

            Divider()

            Button("Quit Hushnote") {
                model.shutdown()
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }
}
