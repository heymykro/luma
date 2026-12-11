import CoreGraphics
import Foundation

enum KeyMode: String, Codable, CaseIterable {
    case all = "all"
    case underMouse = "under-mouse"
}

/// The modifier keys held with 1–5 for the warmth preset shortcuts. A choice
/// of a few pairs rather than a recorder: it moves all five off a combination
/// another app uses, and keeps them on matching keys.
enum PresetModifiers: String, Codable, CaseIterable {
    case controlOption, controlShift, optionShift, controlCommand, optionCommand

    /// In the order macOS writes modifiers: ⌃ ⌥ ⇧ ⌘.
    var symbols: String {
        switch self {
        case .controlOption: return "⌃⌥"
        case .controlShift: return "⌃⇧"
        case .optionShift: return "⌥⇧"
        case .controlCommand: return "⌃⌘"
        case .optionCommand: return "⌥⌘"
        }
    }

    /// For VoiceOver, which doesn't reliably say the modifier glyphs.
    var spoken: String {
        switch self {
        case .controlOption: return "Control Option"
        case .controlShift: return "Control Shift"
        case .optionShift: return "Option Shift"
        case .controlCommand: return "Control Command"
        case .optionCommand: return "Option Command"
        }
    }
}

/// Held with the brightness keys to make the screen warmer or cooler instead
/// of brighter or dimmer.
enum WarmthModifier: String, Codable, CaseIterable {
    case off, control, command, shift, option

    var modifier: FlipModifier? { FlipModifier(rawValue: rawValue) }
}

enum FlipModifier: String, Codable, CaseIterable {
    case option, control, shift, command

    /// CGEventFlags mask bit for this modifier.
    var mask: UInt64 {
        switch self {
        case .option: return CGEventFlags.maskAlternate.rawValue
        case .control: return CGEventFlags.maskControl.rawValue
        case .shift: return CGEventFlags.maskShift.rawValue
        case .command: return CGEventFlags.maskCommand.rawValue
        }
    }

    var symbol: String {
        switch self {
        case .option: return "⌥"
        case .control: return "⌃"
        case .shift: return "⇧"
        case .command: return "⌘"
        }
    }
}

enum HUDPosition: String, Codable, CaseIterable {
    /// Horizontal pill centred below the menu bar and the camera housing
    /// (notch or island) safe area.
    case top
    /// Horizontal system-style pill below the menu bar at the upper right.
    case topRight = "top-right"
    /// Vertical pill sliding out from the left edge.
    case left
    /// Vertical pill sliding out from the right edge.
    case right
}

/// When warmth applies once it's switched on.
enum WarmthSchedule: String, Codable, CaseIterable {
    /// Warm whenever the switch is on.
    case always
    /// `warmFrom`–`warmTo`: 21:00–07:00 until changed in Settings.
    case custom

    /// Test builds of 0.3.0 also had a by-location "sunset" schedule. It is
    /// gone; a settings file that still names it keeps its schedule, on the
    /// set times.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let value = WarmthSchedule(rawValue: raw == "sunset" ? "custom" : raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "unknown schedule \(raw)"))
        }
        self = value
    }
}

/// Persisted app settings. Field names and JSON shape match the Tauri POC so
/// an existing settings.json carries over unchanged.
struct Settings: Codable, Equatable {
    var keyMode: KeyMode = .all
    /// Also treat F14/F15 as brightness keys (off by default: they collide
    /// with real F-key mappings on full-size keyboards).
    var legacyFKeys: Bool = false
    var hudPosition: HUDPosition = .top
    /// Held during a brightness key/scroll to temporarily flip the routing.
    var flipModifier: FlipModifier = .option
    /// Extend every slider below the hardware minimum with software (gamma)
    /// dimming — a too-bright panel can go darker at night.
    var subZero: Bool = false
    /// Global URL schemes are callable by any local app, so automation is an
    /// explicit opt-in rather than an ambient state-changing channel.
    var automationEnabled: Bool = false
    /// Stable UUIDs of displays Luma should leave alone.
    var excluded: [String] = []
    /// Cleared once the first-run welcome has been dismissed.
    var hasOnboarded: Bool = false
    /// Warmth master switch and the level it warms to (see `Warmth`).
    var warmthOn: Bool = false
    var warmth: Float = Warmth.level(kelvin: 3400)
    var warmthSchedule: WarmthSchedule = .always
    /// Minutes since midnight for the custom schedule.
    var warmFrom: Int = 21 * 60
    var warmTo: Int = 7 * 60
    /// Hold the built-in display at its full brightness setting and dim in
    /// software instead, so a panel that pulses when dimmed never has to.
    var flickerFree: Bool = false
    /// Turn off temporal dithering on every display pipe.
    var reduceDither: Bool = false
    /// 1–5 with `presetModifiers` (⌃⌥ to start with) apply the warmth presets.
    /// Off until turned on in Settings, so they never take a combination
    /// someone already uses elsewhere by surprise. A settings file that 0.3.0
    /// saved keeps its value; one it never wrote this key to reads as off.
    var presetHotkeys: Bool = false
    var presetModifiers: PresetModifiers = .controlOption
    /// ⌃ with the brightness keys changes warmth. Luma already owns those
    /// keys, so this takes nothing away from other apps.
    var warmthModifier: WarmthModifier = .control

    /// The flag the key tap looks for, or 0 when off. Sharing the flip
    /// modifier would make one key mean two things, so the flip keeps it.
    var warmthMask: UInt64 {
        guard let m = warmthModifier.modifier, m != flipModifier else { return 0 }
        return m.mask
    }

    // Tolerate missing fields from older versions of the file.
    init() {}
    private static let defaults = Settings()
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Per-field `try?`: one unknown enum case or bad value (e.g. a newer
        // Luma's HUDPosition) falls back to its default instead of failing the
        // whole decode and silently wiping every setting including exclusions.
        keyMode = (try? c.decode(KeyMode.self, forKey: .keyMode)) ?? .all
        legacyFKeys = (try? c.decode(Bool.self, forKey: .legacyFKeys)) ?? false
        hudPosition = (try? c.decode(HUDPosition.self, forKey: .hudPosition)) ?? .top
        flipModifier = (try? c.decode(FlipModifier.self, forKey: .flipModifier)) ?? .option
        subZero = (try? c.decode(Bool.self, forKey: .subZero)) ?? false
        automationEnabled = (try? c.decode(Bool.self, forKey: .automationEnabled)) ?? false
        excluded = (try? c.decode([String].self, forKey: .excluded)) ?? []
        hasOnboarded = (try? c.decode(Bool.self, forKey: .hasOnboarded)) ?? false
        let d = Settings.defaults
        warmthOn = (try? c.decode(Bool.self, forKey: .warmthOn)) ?? d.warmthOn
        warmth = (try? c.decode(Float.self, forKey: .warmth)).flatMap {
            $0.isFinite ? min(1, max(0, $0)) : nil
        } ?? d.warmth
        warmthSchedule = (try? c.decode(WarmthSchedule.self, forKey: .warmthSchedule)) ?? d.warmthSchedule
        warmFrom = (try? c.decode(Int.self, forKey: .warmFrom)).map { (($0 % 1440) + 1440) % 1440 } ?? d.warmFrom
        warmTo = (try? c.decode(Int.self, forKey: .warmTo)).map { (($0 % 1440) + 1440) % 1440 } ?? d.warmTo
        flickerFree = (try? c.decode(Bool.self, forKey: .flickerFree)) ?? d.flickerFree
        reduceDither = (try? c.decode(Bool.self, forKey: .reduceDither)) ?? d.reduceDither
        presetHotkeys = (try? c.decode(Bool.self, forKey: .presetHotkeys)) ?? d.presetHotkeys
        presetModifiers = (try? c.decode(PresetModifiers.self, forKey: .presetModifiers)) ?? d.presetModifiers
        warmthModifier = (try? c.decode(WarmthModifier.self, forKey: .warmthModifier)) ?? d.warmthModifier
    }
}

/// `levels.json` stays a flat string-to-number map for downgrade compatibility.
/// Reserved metadata keys record the coordinate space of each real display
/// value, so a sub-zero toggle remains recoverable even if settings.json and
/// levels.json are interrupted between their independent atomic writes.
enum SavedLevelSpace: Int, Equatable {
    case hardware = 0
    case subZero = 1
    case gamma = 2
}

struct SavedLevel: Equatable {
    var value: Float
    var space: SavedLevelSpace?

    /// Resolve an entry once its current backend is known. Legacy entries have
    /// no marker and retain the old behavior: treat their number as already in
    /// the active coordinate space, then tag it on the next save.
    @discardableResult
    mutating func resolve(for backend: Backend, subZero enabled: Bool) -> Float {
        switch backend {
        case .apple, .ddc:
            let target: SavedLevelSpace = enabled ? .subZero : .hardware
            if space == .hardware, enabled {
                value = BrightnessController.logicalLevel(backlight: value, subZero: true)
            } else if space == .subZero, !enabled {
                value = BrightnessController.splitSubZero(value).backlight
            }
            // A legacy value, or a display that changed from software to a
            // hardware backend, has no exact cross-backend conversion. Keep
            // its numeric level and establish the current hardware mapping.
            space = target
        case .gamma:
            // Gamma-only brightness always uses its own 0...1 slider domain;
            // the global sub-zero backlight mapping must never transform it.
            space = .gamma
        case .none:
            break
        }
        return value
    }
}

enum ConfigFiles {
    private static let levelMetadataPrefix = "__luma.level-meta.v1."
    private static let levelSpacePrefix = levelMetadataPrefix + "space."
    private static let levelShadowPrefix = levelMetadataPrefix + "shadow."

    private static var supportBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// ~/Library/Application Support/Luma
    static var directory: URL {
        let dir = supportBase.appendingPathComponent("Luma", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var settings: URL { directory.appendingPathComponent("settings.json") }
    static var levels: URL { directory.appendingPathComponent("levels.json") }

    static func decodeSavedLevels(_ raw: [String: Float]) -> [String: SavedLevel] {
        var result: [String: SavedLevel] = [:]
        for (key, value) in raw where !key.hasPrefix(levelMetadataPrefix) {
            guard value.isFinite else { continue }
            // Older builds preserve unknown metadata keys, but can update the
            // real UUID value without its marker. Trust a marker only while an
            // atomically written shadow still equals the associated value.
            let marker = raw[levelShadowPrefix + key] == value
                ? raw[levelSpacePrefix + key].flatMap { rawValue -> SavedLevelSpace? in
                    guard rawValue.isFinite, let value = Int(exactly: rawValue) else { return nil }
                    return SavedLevelSpace(rawValue: value)
                }
                : nil
            result[key] = SavedLevel(value: min(max(value, 0), 1), space: marker)
        }
        return result
    }

    static func encodeSavedLevels(_ entries: [String: SavedLevel]) -> [String: Float] {
        var raw: [String: Float] = [:]
        for (uuid, entry) in entries where !uuid.hasPrefix(levelMetadataPrefix) {
            raw[uuid] = entry.value
            if let space = entry.space {
                raw[levelSpacePrefix + uuid] = Float(space.rawValue)
                raw[levelShadowPrefix + uuid] = entry.value
            }
        }
        return raw
    }

    static func loadSavedLevels() -> [String: SavedLevel]? {
        load([String: Float].self, from: levels).map(decodeSavedLevels)
    }

    @discardableResult
    static func saveSavedLevels(_ entries: [String: SavedLevel]) -> Bool {
        save(encodeSavedLevels(entries), to: levels)
    }

    /// `quarantine: false` is for hot-reload: a file caught mid-save by an
    /// editor is simply not applied yet, rather than renamed out from under it.
    static func load<T: Decodable>(_ type: T.Type, from url: URL, quarantine: Bool = true) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil } // missing = normal
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            guard quarantine else { return nil }
            // Corrupt/unreadable: preserve it as .bad rather than let the next
            // save silently overwrite the user's real data.
            let bad = url.appendingPathExtension("bad")
            try? FileManager.default.removeItem(at: bad)
            try? FileManager.default.moveItem(at: url, to: bad)
            Log.note("config: \(url.lastPathComponent) unreadable — moved to \(bad.lastPathComponent)")
            return nil
        }
    }

    @discardableResult
    static func save<T: Encodable>(_ value: T, to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(value).write(to: url, options: .atomic)
            return true
        } catch {
            let nsError = error as NSError
            Log.note("config: failed to save \(url.lastPathComponent) "
                     + "(\(nsError.domain) \(nsError.code))")
            return false
        }
    }
}
