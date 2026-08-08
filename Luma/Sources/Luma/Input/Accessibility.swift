import ApplicationServices
import AppKit
import Foundation

enum Accessibility {
    static var trusted: Bool {
        AXIsProcessTrusted()
    }

    /// Check trust, showing the system Accessibility prompt if not granted.
    @discardableResult
    static func prompt() -> Bool {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    static func openSystemSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}
