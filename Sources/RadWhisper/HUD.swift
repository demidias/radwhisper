import AppKit
import SwiftUI

/// Indicateur flottant discret, en bas de l'écran. Ne prend jamais le focus
/// et laisse passer les clics.
@MainActor
final class HUDModel: ObservableObject {
    enum Phase: Equatable { case hidden, loading, listening, transcribing, refining, done, info, warning }
    @Published var phase: Phase = .hidden
    @Published var message = ""
    @Published var level: Float = 0
}

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        HStack(spacing: 10) {
            icon.frame(width: 18, height: 18)
            if model.phase == .listening {
                LevelBars(level: model.level)
            }
            if !model.message.isEmpty {
                Text(model.message)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(2)
                    .foregroundStyle(.primary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var icon: some View {
        switch model.phase {
        case .listening: Image(systemName: "mic.fill").foregroundStyle(.red)
        case .transcribing, .loading, .refining: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .info, .hidden: Image(systemName: "waveform").foregroundStyle(.secondary)
        }
    }
}

struct LevelBars: View {
    let level: Float
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<8, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Float(i) / 8 < level ? Color.red : Color.secondary.opacity(0.3))
                    .frame(width: 3, height: 6 + CGFloat(i) * 1.5)
            }
        }
        .animation(.easeOut(duration: 0.08), value: level)
    }
}

@MainActor
final class HUDController {
    let model = HUDModel()
    private let panel: NSPanel
    private var hideWork: DispatchWorkItem?
    private var levelTimer: Timer?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 64),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: HUDView(model: model))
    }

    func show(_ phase: HUDModel.Phase, _ message: String = "", autoHide: TimeInterval? = nil) {
        hideWork?.cancel()
        model.phase = phase
        model.message = message
        position()
        panel.orderFrontRegardless()
        if let t = autoHide {
            let w = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: w)
        }
    }

    func hide() {
        stopLevel()
        model.phase = .hidden
        panel.orderOut(nil)
    }

    func startLevel(_ read: @escaping () -> Float) {
        stopLevel()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.level = read() }
        }
    }

    func stopLevel() {
        levelTimer?.invalidate()
        levelTimer = nil
        model.level = 0
    }

    private func position() {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let f = screen?.visibleFrame else { return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.minY + 40))
    }
}
