import Foundation

/// A parsed luma:// action. One command vocabulary shared by the URL scheme
/// (today) and hotkeys / Shortcuts (later), so there's a single place that
/// knows what Luma can be told to do.
///
///   luma://set?level=40                     set every display to 40%
///   luma://set?display=<uuid>&level=70      set one display
///   luma://up   luma://down                 step brightness
///   luma://profile/Movie                    apply a saved profile
///   luma://pause            luma://pause?on=true
///   luma://warm?level=40    set Night Shift warmth (also turns it on)
///   luma://warm?on=false    turn warmth off without changing its level
enum LumaCommand {
    case setAll(Float)
    case setDisplay(uuid: String, level: Float)
    case step(up: Bool)
    case profile(String)
    case pause(Bool?) // nil = toggle
    /// level nil = leave the strength alone; on nil = toggle.
    case warm(level: Float?, on: Bool?)

    static func parse(_ url: URL) -> LumaCommand? {
        guard url.scheme?.lowercased() == "luma" else { return nil }
        let action = (url.host ?? url.pathComponents.dropFirst().first ?? "").lowercased()
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func query(_ key: String) -> String? { items.first { $0.name == key }?.value }
        func level(_ s: String?) -> Float? {
            guard let n = s.flatMap(Float.init), n.isFinite, (0...100).contains(n) else {
                return nil
            }
            return n / 100
        }
        func boolean(_ s: String) -> Bool? {
            switch s.lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: return nil
            }
        }

        switch action {
        case "set":
            guard let lvl = level(query("level")) else { return nil }
            if let uuid = query("display") { return .setDisplay(uuid: uuid, level: lvl) }
            return .setAll(lvl)
        case "up": return .step(up: true)
        case "down": return .step(up: false)
        case "profile":
            let path = url.pathComponents.dropFirst().joined(separator: "/")
            let name = query("name") ?? (path.isEmpty ? nil : path)
            return name.flatMap { $0.isEmpty ? nil : .profile($0) }
        case "pause":
            if let raw = query("on") {
                guard let on = boolean(raw) else { return nil }
                return .pause(on)
            }
            return .pause(nil)
        case "warm":
            let rawLevel = query("level")
            let lvl = level(rawLevel)
            if rawLevel != nil, lvl == nil { return nil }
            let on: Bool?
            if let raw = query("on") {
                guard let parsed = boolean(raw) else { return nil }
                on = parsed
            } else {
                on = nil
            }
            // Bare luma://warm toggles; a level implies you want it on.
            return .warm(level: lvl, on: lvl == nil && on == nil ? nil : (on ?? true))
        default:
            return nil
        }
    }
}
