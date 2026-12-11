import AppKit
import Darwin
import ServiceManagement

enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @discardableResult
    static func set(enabled: Bool) -> Bool {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return isEnabled == enabled
        } catch {
            NSLog("[luma] launch-at-login toggle failed: \(error)")
            return false
        }
    }

    /// Whether macOS started this process at login, rather than someone opening
    /// it. Pass the Apple event being handled while the app finishes launching.
    static func startedByLogin(event: NSAppleEventDescriptor?) -> Bool {
        let marked = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
                == OSType(keyAELaunchedAsLogInItem)
        return startedByLogin(marked: marked, loginItemOn: isEnabled,
                              sinceLogin: secondsSinceConsoleLogin())
    }

    /// Login items are meant to be marked as such in their open event, but a
    /// login item registered through SMAppService is not reliably marked. So a
    /// launch with the login item on, within 90 seconds of logging in, counts too.
    /// ponytail: a 90 s heuristic; someone opening Luma by hand that soon after
    /// logging in gets the quiet launch. Harmless, so not worth more machinery.
    static func startedByLogin(marked: Bool, loginItemOn: Bool, sinceLogin: TimeInterval?) -> Bool {
        if marked { return true }
        guard loginItemOn, let sinceLogin else { return false }
        return sinceLogin >= 0 && sinceLogin < 90
    }

    /// Seconds since this user's latest console (graphical) login, from the
    /// system's login records; nil if there is none.
    private static func secondsSinceConsoleLogin() -> TimeInterval? {
        let me = NSUserName()
        var latest: TimeInterval?
        setutxent()
        defer { endutxent() }
        while let record = getutxent() {
            var entry = record.pointee
            guard entry.ut_type == USER_PROCESS else { continue }
            let user = withUnsafeBytes(of: &entry.ut_user) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let line = withUnsafeBytes(of: &entry.ut_line) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard user == me, line == "console" else { continue }
            let at = TimeInterval(entry.ut_tv.tv_sec) + TimeInterval(entry.ut_tv.tv_usec) / 1_000_000
            latest = max(latest ?? at, at)
        }
        return latest.map { Date().timeIntervalSince1970 - $0 }
    }
}
