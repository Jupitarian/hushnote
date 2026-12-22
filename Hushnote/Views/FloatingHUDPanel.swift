import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class FloatingHUDState {
    enum Mode: Equatable {
        case hidden
        case listening
        case pasted(String)
        case error(String)
    }

    var mode: Mode = .hidden
    var partialText: String = ""
    var barLevels: [Float] = Array(repeating: 0, count: 7)
}

/// Non-activating bottom-center floating capsule that shows live dictation status without stealing focus.
@MainActor
final class FloatingHUDController {
    let state = FloatingHUDState()

    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?

    func showListening(partialText: String, barLevels: [Float]) {
        hideTask?.cancel()
        hideTask = nil
        state.mode = .listening
        state.partialText = partialText
        state.barLevels = barLevels
        ensurePanelVisible()
    }

    func update(partialText: String, barLevels: [Float]) {
        guard case .listening = state.mode else { return }
        state.partialText = partialText
        state.barLevels = barLevels
        repositionPanel()
    }

    func flashPasted(_ text: String) {
        hideTask?.cancel()
        let preview = text.count > 44 ? String(text.prefix(44)) + "…" : text
        state.mode = .pasted(preview)
        ensurePanelVisible()

        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    func flashError(_ message: String) {
        hideTask?.cancel()
        state.mode = .error(message)
        ensurePanelVisible()

        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    func hide() {
        hideTask?.cancel()
        hideTask = nil
        state.mode = .hidden
        panel?.orderOut(nil)
    }

    private func ensurePanelVisible() {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 52),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.contentView = NSHostingView(rootView: FloatingHUDView(state: state))
            panel = p
        }
        repositionPanel()
        panel?.orderFrontRegardless()
    }

    private func repositionPanel() {
        guard let panel else { return }
        let fitting = panel.contentView?.fittingSize ?? NSSize(width: 240, height: 48)
        let width = max(180, min(520, fitting.width))
        let height = max(44, fitting.height)

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let frame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let x = frame.midX - width / 2
        let y = frame.minY + 92
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}

private struct FloatingHUDView: View {
    var state: FloatingHUDState

    var body: some View {
        HStack(spacing: 10) {
            switch state.mode {
            case .hidden:
                EmptyView()
            case .listening:
                Circle()
                    .fill(Color.red)
                    .frame(width: 8, height: 8)
                HStack(spacing: 3) {
                    ForEach(0..<7, id: \.self) { i in
                        let raw = i < state.barLevels.count ? CGFloat(state.barLevels[i]) : 0
                        let level = max(0.18, min(1.0, raw))
                        Capsule()
                            .fill(Color.red.opacity(0.9))
                            .frame(width: 3, height: 4 + level * 14)
                            .animation(.easeOut(duration: 0.08), value: level)
                    }
                }
                .frame(height: 18)
                Text(state.partialText.isEmpty ? "Listening…" : state.partialText)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.head)
            case .pasted(let preview):
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(preview.isEmpty ? "Pasted" : "Pasted · \(preview)")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            case .error(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
        )
        .fixedSize()
    }
}
