import AppKit
import AwesoMuxConfig
import Carbon.HIToolbox
import DesignSystem
import SwiftUI

struct ShortcutCaptureButton: View {
    let binding: KeyBinding
    var idleTitle = "Record"
    let onCapture: (ShortcutBindingConfig) -> Void
    @State private var isCapturing = false
    @State private var monitor: Any?
    @State private var captureID = UUID()
    @MainActor private static var activeCapture: (id: UUID, stop: () -> Void)?

    var body: some View {
        Button(isCapturing ? "Press Keys" : idleTitle) {
            isCapturing.toggle()
        }
        .buttonStyle(.bordered)
        .onChange(of: isCapturing) { _, capturing in
            capturing ? startCapture() : stopCapture()
        }
        .onDisappear {
            stopCapture()
        }
        .accessibilityLabel("Record shortcut for \(binding.action)")
    }

    private func startCapture() {
        guard monitor == nil else { return }
        if let previous = Self.activeCapture {
            previous.stop()
            TerminalAccessibilityAnnouncer.announce(
                String(
                    localized: "Previous shortcut recording canceled. Press keys for \(binding.action).",
                    comment: "VoiceOver announcement when switching between shortcut recorders."
                )
            )
        }
        Self.activeCapture = (captureID, stopCapture)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard isCapturing else { return event }
            if ShortcutCapture.shouldCancel(event) {
                isCapturing = false
                return nil
            }
            guard let captured = ShortcutCapture.capturedBinding(from: event) else {
                NSSound.beep()
                return nil
            }
            onCapture(captured)
            isCapturing = false
            return nil
        }
    }

    private func stopCapture() {
        if Self.activeCapture?.id == captureID { Self.activeCapture = nil }
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        isCapturing = false
    }
}

enum ShortcutCapture {
    static func shouldCancel(_ event: NSEvent) -> Bool {
        event.keyCode == UInt16(kVK_Escape)
            && ShortcutEventMatcher.normalizedModifierFlags(for: event).isEmpty
    }

    static func capturedBinding(from event: NSEvent) -> ShortcutBindingConfig? {
        guard let key = ShortcutKeyResolver.configKey(for: event) else {
            return nil
        }
        let modifiers = ShortcutEventMatcher.normalizedModifierFlags(for: event)
            .shortcutModifiers
        return ShortcutBindingConfig(key: key, modifiers: modifiers)
    }
}

struct ShortcutCollisionMessage: Equatable {
    let text: String
}

private extension NSEvent.ModifierFlags {
    var shortcutModifiers: [ShortcutModifier] {
        [
            contains(.control) ? .control : nil,
            contains(.option) ? .option : nil,
            contains(.shift) ? .shift : nil,
            contains(.command) ? .command : nil,
        ].compactMap { $0 }
    }
}
