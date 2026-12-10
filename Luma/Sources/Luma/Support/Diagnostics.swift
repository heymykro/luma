import AppKit
import Foundation

enum Diagnostics {
    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    static var buildFlavor: String? { Bundle.main.infoDictionary?["LumaBuildFlavor"] as? String }

    /// Human-readable state dump for bug reports; copied to the clipboard
    /// from the tray menu. Stable display IDs, names, UUIDs, and profile names
    /// are redacted, but users should still review technical data before sharing.
    static func text(store: Store) -> String {
        let settings = store.settings.get()
        let macos = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif

        var out = """
        Luma \(appVersion)\(buildFlavor.map { " · " + $0 } ?? "") diagnostics
        macOS \(macos) (\(arch))
        Accessibility: \(Accessibility.trusted ? "granted" : "not granted")
        Paused: \(store.paused.get())

        Displays:

        """
        for (index, d) in store.displays.get().enumerated() {
            let vendor = String(DisplayManager.vendor(d.id), radix: 16)
            out += "- display=\(index + 1) backend=\(d.backend.rawValue) vendor=0x\(vendor)"
            out += " builtin=\(d.builtin) brightness=\(String(format: "%.2f", d.brightness))"
            out += " excluded=\(d.excluded)\(d.writeFailed ? " WRITE-FAILED" : "")\n"
        }
        // What each screen reports about itself. Luma takes its geometry from
        // these values and never from a model name, so a dump from hardware
        // Luma has not been run on (a display with a camera island, an OLED
        // panel) says exactly what would need attention. Read-only, and no
        // names, serials or model identifiers.
        out += "\nScreens:\n"
        for (index, screen) in NSScreen.screens.enumerated() {
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
                .uint32Value ?? 0
            let frame = screen.frame, insets = screen.safeAreaInsets
            func size(_ rect: NSRect?) -> String {
                rect.map { "\(Int($0.width))x\(Int($0.height))" } ?? "none"
            }
            out += "- screen=\(index + 1) points=\(Int(frame.width))x\(Int(frame.height))"
            out += " scale=\(screen.backingScaleFactor)"
            out += " pixels=\(CGDisplayPixelsWide(id))x\(CGDisplayPixelsHigh(id))"
            out += " safeTop=\(insets.top) safeLeft=\(insets.left) safeRight=\(insets.right)"
            out += " auxLeft=\(size(screen.auxiliaryTopLeftArea)) auxRight=\(size(screen.auxiliaryTopRightArea))"
            out += " menuBar=\(frame.maxY - screen.visibleFrame.maxY)"
            out += " appleCanChange=\(AppleBrightness.canChange(id)) appleReads=\(AppleBrightness.get(id) != nil)"
            out += " gammaCapacity=\(CGDisplayGammaTableCapacity(id))"
            out += " edr=\(screen.maximumExtendedDynamicRangeColorComponentValue)"
            out += "/\(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)\n"
        }
        out += "Status bar: thickness=\(NSStatusBar.system.thickness) strip=\(store.menuBarStrip.get())\n"

        out += "\nSettings: keys=\(settings.keyMode.rawValue) hud=\(settings.hudPosition.rawValue)"
        out += " legacyFKeys=\(settings.legacyFKeys) flip=\(settings.flipModifier.rawValue)"
        out += " subZero=\(settings.subZero) flickerFree=\(settings.flickerFree)"
        out += " reduceDither=\(settings.reduceDither)"
        out += " warmth=\(settings.warmthOn ? Warmth.label(settings.warmth) : "off")"
        out += " schedule=\(settings.warmthSchedule.rawValue)\n"

        let log = Log.recent()
        if !log.isEmpty {
            out += "\nRecent activity (\(log.count)):\n" + log.map(redacted).joined(separator: "\n") + "\n"
        }
        return out
    }

    static func redacted(_ line: String) -> String {
        line.replacingOccurrences(of: #"display [0-9]+"#,
                                  with: "display [redacted]",
                                  options: .regularExpression)
            .replacingOccurrences(of: #"(?s)^profile saved(?:: .*)? \(([0-9]+) displays\)$"#,
                                  with: "profile saved ($1 displays)",
                                  options: .regularExpression)
            .replacingOccurrences(of: #"(?s)^profile applied(?:: .*)?$"#,
                                  with: "profile applied",
                                  options: .regularExpression)
    }

    static func copyToClipboard(store: Store) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text(store: store), forType: .string)
    }
}
