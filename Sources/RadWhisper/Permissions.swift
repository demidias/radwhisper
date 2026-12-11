import AppKit
import AVFoundation
import ApplicationServices
import os

enum Log {
    static let app = Logger(subsystem: "fr.radwhisper", category: "app")
}

/// Autorisations macOS nécessaires :
/// - Micro (AVFoundation) ;
/// - Accessibilité : intercepter les raccourcis, simuler Cmd+V, lire le texte autour du curseur ;
/// - Surveillance de l'entrée : boutons HID du micro de dictée.
enum Permissions {
    static var accessibility: Bool { AXIsProcessTrusted() }
    static var inputMonitoring: Bool { CGPreflightListenEventAccess() }
    static var microphone: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    static func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
    }

    static func requestMicrophone(_ done: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
    }

    static func openSettings(_ pane: String) {
        // pane : "Privacy_Accessibility", "Privacy_ListenEvent", "Privacy_Microphone"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    static var summary: String {
        func mark(_ b: Bool) -> String { b ? "✓" : "✗" }
        return """
        \(mark(microphone == .authorized)) Micro
        \(mark(accessibility)) Accessibilité (raccourcis, collage, champs)
        \(mark(inputMonitoring)) Surveillance de l'entrée (boutons du micro USB)
        """
    }
}
