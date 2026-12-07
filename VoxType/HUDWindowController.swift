import AppKit
import SwiftUI

/// Manages the floating, borderless, non-activating `NSPanel` that displays the HUD.
final class HUDWindowController {
    private var panel: NSPanel?
    private let model = HUDModel()
    private var hideTimer: Timer?

    // MARK: - Public

    func show() {
        hideTimer?.invalidate()
        hideTimer = nil
        model.preview = ""
        model.message = nil
        model.state = .recording
        model.audioLevel = 0

        if let panel {
            position(panel)
            panel.orderFrontRegardless()
            return
        }

        let hosting = NSHostingView(rootView: FloatingHUDView(model: model))
        let panel = VoxHUDPanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: 36),
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting

        position(panel)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func hide(after delay: TimeInterval = 0) {
        hideTimer?.invalidate()
        if delay <= 0 {
            dismissNow()
            return
        }
        hideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.dismissNow()
        }
    }

    func updateAudioLevel(_ level: Float) {
        guard abs(level - model.audioLevel) >= 0.015 || (level == 0 && model.audioLevel != 0) else { return }
        model.audioLevel = level
    }

    /// Live transcript tail shown next to the waveform while recording.
    func updatePreview(_ text: String) {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        guard flat != model.preview else { return }
        model.preview = flat
        if let panel { position(panel) }
    }

    func updateState(_ state: HUDState, message: String? = nil) {
        model.message = message
        model.state = state
        // Reposition after state change since frame width differs per state
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel else { return }
            self.position(panel)
        }
    }

    // MARK: - Private

    private func dismissNow() {
        hideTimer = nil
        panel?.orderOut(nil)
        model.preview = ""
        model.message = nil
        model.audioLevel = 0
    }

    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let frame = screen.visibleFrame
        let size = FloatingHUDView.size(state: model.state, preview: model.preview, message: model.message)
        // Keep the top edge fixed so the pill grows downward.
        let rect = NSRect(x: frame.midX - size.width / 2, y: frame.maxY - 84 - size.height,
                          width: size.width, height: size.height)
        guard panel.frame != rect else { return }
        panel.setFrame(rect, display: true)
    }
}

// MARK: - VoxHUDPanel

private final class VoxHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}