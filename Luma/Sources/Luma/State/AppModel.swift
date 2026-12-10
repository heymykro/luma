import AppKit
import SwiftUI

func promptForProfileName() -> String? {
    let alert = NSAlert()
    alert.messageText = "Save Brightness Preset"
    alert.informativeText = "Name this set of brightness and warmth levels."
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
    field.placeholderString = "Day"
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return nil }
    if ProfileStore.load().profiles[name] != nil {
        let replace = NSAlert()
        replace.messageText = "Replace “\(name)”?"
        replace.informativeText = "A brightness preset with this name already exists."
        replace.addButton(withTitle: "Replace")
        replace.addButton(withTitle: "Cancel")
        guard replace.runModal() == .alertFirstButtonReturn else { return nil }
    }
    return name
}

/// Main-actor mirror of the Store for SwiftUI. The engine mutates the Store
/// from its own threads; `refresh()` re-reads it (wired to Store.onChange).
final class AppModel: ObservableObject {
    @Published var displays: [DisplayInfo] = []
    @Published var settings = Settings()
    @Published var paused = false
    @Published var axTrusted = true
    @Published var launchAtLogin = false
    @Published var panelMaxHeight: CGFloat = 700

    let controller: BrightnessController
    /// The header mark, kept in step with the menu-bar icon by the app delegate.
    let logo = LiveLogo()
    /// Set by the app delegate once the hotkeys are registered.
    var hotkeys: Hotkeys?
    private let store: Store
    /// Called after a panel-initiated brightness change so the menu bar
    /// icon can redraw (the engine paths go through Store.onChange instead).
    var onAdjust: (() -> Void)?

    init(store: Store, controller: BrightnessController) {
        self.store = store
        self.controller = controller
        refresh()
    }

    func refresh() {
        // Publish only real changes: every assignment re-renders the panel.
        let newDisplays = store.displays.get()
        if newDisplays != displays { displays = newDisplays }
        if !allMixed, !active.isEmpty { lastAllValue = nil }
        let newSettings = store.settings.get()
        if newSettings != settings { settings = newSettings }
        let newPaused = store.paused.get()
        if newPaused != paused { paused = newPaused }
    }

    /// Non-excluded, controllable displays (what sliders and keys touch).
    var active: [DisplayInfo] { displays.filter { !$0.excluded && $0.backend != .none } }

    func setBrightness(id: CGDirectDisplayID, value: Float) {
        controller.apply(id: id, value: value)
        refresh()
        onAdjust?()
    }

    func updateSettings(_ mutate: (inout Settings) -> Void) {
        // Notifications refresh the UI asynchronously. Start from canonical
        // state so a second change cannot undo the first before that refresh.
        var copy = store.settings.get()
        mutate(&copy)
        store.updateSettings(copy)
        settings = store.settings.get()
    }

    func setPaused(_ on: Bool) {
        paused = on
        store.paused.set(on)
        store.notifyChanged()
    }

    func setDisplay(id: CGDirectDisplayID, included: Bool) {
        controller.setExcluded(id: id, excluded: !included)
        refresh()
    }

    // MARK: - Warmth

    /// The level the screen is at right now, after the schedule's fade.
    @Published private(set) var warmthNow: Float = 0
    /// A manual change shows at full strength at once, whatever the schedule
    /// says, and holds until the schedule reaches full strength itself or
    /// the warm window ends, whichever comes first.
    private var holdUntil: Date?

    /// The warm window in minutes since midnight, for the selected schedule.
    func warmWindow(_ s: Settings, on date: Date = Date()) -> (from: Int, to: Int) {
        switch s.warmthSchedule {
        case .always: return (0, 0)
        case .custom: return (s.warmFrom, s.warmTo)
        case .sun:
            guard let here = LocationOnce.shared.coordinate,
                  let solar = SolarTimes.riseAndSet(latitude: here.latitude,
                                                    longitude: here.longitude, on: date)
            else { return (21 * 60, 7 * 60) }
            func minutes(_ d: Date) -> Int {
                let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                return (c.hour ?? 0) * 60 + (c.minute ?? 0)
            }
            return (minutes(solar.sunset), minutes(solar.sunrise))
        }
    }

    func effectiveWarmth(at date: Date = Date()) -> Float {
        let s = store.settings.get()
        guard s.warmthOn else { return 0 }
        guard s.warmthSchedule != .always else { return s.warmth }
        let window = warmWindow(s, on: date)
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        let ramp = Warmth.scheduleRamp(minute: (c.hour ?? 0) * 60 + (c.minute ?? 0),
                                       from: window.from, to: window.to)
        if let until = holdUntil {
            if let share = Warmth.heldShare(ramp: ramp,
                                            minutesLeft: until.timeIntervalSince(date) / 60) {
                return s.warmth * share
            }
            holdUntil = nil   // expired, or the schedule has caught up
        }
        return s.warmth * ramp
    }

    /// Re-evaluate and repaint. Cheap when nothing moved; called on a
    /// one-minute tick, on wake, and after every warmth edit.
    ///
    /// `animated` is for a deliberate, one-off change (the switch, a preset,
    /// a shortcut): the screen fades there instead of snapping. A slider
    /// drag and the schedule's own minute-by-minute steps are not animated;
    /// either one takes over from a fade in progress.
    func applyWarmth(force: Bool = false, animated: Bool = false) {
        let target = effectiveWarmth()
        guard animated, !force, abs(target - warmthNow) > 0.01 else {
            fadeTimer?.invalidate()
            fadeTimer = nil
            guard force || abs(target - warmthNow) > 0.001 else { return }
            warmthNow = target
            controller.setWarmth(level: target)
            return
        }
        fadeTimer?.invalidate()
        let start = warmthNow, began = Date()
        // `.common`, so the fade keeps running while a control is tracking.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let progress = Date().timeIntervalSince(began) / Warmth.fadeDuration
            let level = Warmth.fade(from: start, to: target, progress: progress)
            self.warmthNow = level
            self.controller.setWarmth(level: level)
            if progress >= 1 {
                timer.invalidate()
                self.fadeTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
    }

    private var fadeTimer: Timer?

    /// Pin the current schedule phase so a manual change shows immediately.
    private func holdManualChange() {
        let s = store.settings.get()
        guard s.warmthSchedule != .always else { holdUntil = nil; return }
        let window = warmWindow(s)
        let now = Date()
        let c = Calendar.current.dateComponents([.hour, .minute], from: now)
        let wait = Warmth.holdMinutes(minute: (c.hour ?? 0) * 60 + (c.minute ?? 0),
                                      windowEnd: window.to)
        holdUntil = now.addingTimeInterval(Double(wait) * 60)
    }

    func setWarmthOn(_ on: Bool) {
        updateSettings {
            $0.warmthOn = on
            // Dragging to the off end leaves a level too faint to see behind;
            // switching back on should warm the screen, not appear to do nothing.
            if on, $0.warmth < 0.05 { $0.warmth = Warmth.level(kelvin: 3400) }
        }
        holdUntil = nil
        applyWarmth(animated: true)
    }

    // MARK: - Master brightness

    private var lastAllValue: Float?

    var allMixed: Bool {
        Set(active.map { Int(($0.brightness * 100).rounded()) }).count > 1
    }

    /// When displays differ, the master stays where it was last left rather
    /// than showing an average nobody set.
    var allValue: Float {
        let mean = active.isEmpty ? 0 : active.map(\.brightness).reduce(0, +) / Float(active.count)
        return allMixed ? (lastAllValue ?? mean) : mean
    }

    /// The master slider: every managed display to one level.
    func setAllBrightness(_ value: Float) {
        lastAllValue = value
        controller.applyAll(value: value)
        refresh()
        onAdjust?()
    }

    /// Dragging means you want it on and visible now, schedule or not.
    func setWarmthLevel(_ level: Float, animated: Bool = false) {
        updateSettings { $0.warmth = min(1, max(0, level)); $0.warmthOn = true }
        holdManualChange()
        applyWarmth(animated: animated)
    }

    /// luma://warm. A level of 0 means off; `on: false` beside a level stores
    /// the level without ever painting it; bare toggles.
    func setWarmth(level: Float?, on: Bool?) {
        if let level, level > 0, on != false {
            setWarmthLevel(level, animated: true)
        } else if let level, level > 0 {
            updateSettings { $0.warmth = min(1, level) }
            setWarmthOn(false)
        } else if level != nil {
            setWarmthOn(false)
        } else {
            setWarmthOn(on ?? !store.settings.get().warmthOn)
        }
    }

    func applyPreset(_ preset: Warmth.Preset) {
        if preset.level == 0 {
            setWarmthOn(false)
        } else {
            setWarmthLevel(preset.level, animated: true)
        }
    }

    /// Which preset chip reads as selected, if any.
    var selectedPreset: String? {
        guard settings.warmthOn else { return "Neutral" }
        return Warmth.presets.first { abs($0.level - settings.warmth) < 0.01 }?.name
    }

    func setWarmthSchedule(_ schedule: WarmthSchedule) {
        updateSettings { $0.warmthSchedule = schedule }
        holdUntil = nil
        // The fix is asked for here and nowhere else: only someone who picked
        // a sunset schedule has any reason to be prompted.
        if schedule == .sun, LocationOnce.shared.coordinate == nil {
            LocationOnce.shared.request { [weak self] in
                self?.objectWillChange.send()
                self?.applyWarmth()
            }
        }
        applyWarmth()
    }

    func setWarmTimes(from: Int, to: Int) {
        updateSettings { $0.warmFrom = from; $0.warmTo = to }
        holdUntil = nil
        applyWarmth()
    }

    /// Whether tonight's real sunset and sunrise are known (a location fix
    /// landed); otherwise the sunset schedule runs on its fixed fallback.
    var hasSunTimes: Bool { LocationOnce.shared.coordinate != nil }

    /// What the panel says while warmth is on but waiting for its window.
    var warmStartText: String {
        let from = warmWindow(settings).from
        return String(format: "From %02d:%02d", from / 60, from % 60)
    }

    /// Which Settings page to show next time it opens ("displays"), if any.
    @Published var requestedSettingsPage: String?

    /// "Sunset to sunrise · 16:42–07:31", or why the times are a guess.
    var scheduleLine: String {
        let s = settings
        func clock(_ m: Int) -> String { String(format: "%02d:%02d", m / 60, m % 60) }
        let w = warmWindow(s)
        switch s.warmthSchedule {
        case .always: return "On whenever warmth is on"
        case .custom: return "\(clock(w.from))–\(clock(w.to))"
        case .sun:
            if LocationOnce.shared.coordinate == nil {
                return LocationOnce.shared.isDenied || LocationOnce.shared.isUnavailable
                    ? "No location · using 21:00–07:00" : "Finding sunset\u{2026}"
            }
            return "\(clock(w.from))–\(clock(w.to))"
        }
    }

    func setFlickerFree(_ on: Bool) {
        controller.setFlickerFree(on)
        settings = store.settings.get()
    }

    func setPresetHotkeys(_ on: Bool) {
        updateSettings { $0.presetHotkeys = on }
        hotkeys?.setEnabled(on)
    }

    func setReduceDither(_ on: Bool) {
        updateSettings { $0.reduceDither = on }
        Dither.set(enabled: !on)
    }

    /// Sub-zero changes the slider→hardware mapping, so re-apply live levels.
    func setSubZero(_ on: Bool) {
        controller.setSubZero(on)
    }

    // MARK: - Settings menu

    var versionDisplay: String { Version.display(Diagnostics.appVersion) }
    var isPrerelease: Bool { Version.isPrerelease(Diagnostics.appVersion) }

    /// Cached: the views read this on every render, and loading meant a disk
    /// read plus a JSON decode each time.
    @Published private(set) var profileNames: [String] = ProfileStore.load().names

    func reloadProfiles() {
        let names = ProfileStore.load().names
        if names != profileNames { profileNames = names }
    }

    /// Presets carry warmth beside the per-display levels, under a key no
    /// display UUID can collide with (0 = warmth off). Older presets have no
    /// key and leave warmth alone.
    static let profileWarmthKey = "__luma.warmth"

    func applyProfile(_ name: String) {
        controller.applyProfile(name)
        // Restore the setting and let the schedule decide what is visible:
        // a preset saved by day under a night schedule must not pin warmth on.
        if let w = ProfileStore.load().profiles[name]?[Self.profileWarmthKey], w.isFinite {
            updateSettings { $0.warmth = w > 0 ? min(1, w) : $0.warmth; $0.warmthOn = w > 0 }
            holdUntil = nil
            applyWarmth(animated: true)
        }
        refresh()
    }

    func deleteProfileDialog(_ name: String) {
        let alert = NSAlert()
        alert.messageText = "Delete “\(name)”?"
        alert.informativeText = "This cannot be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        controller.deleteProfile(name)
        reloadProfiles()
    }

    func refreshDisplays() { controller.scheduleRescan() }

    func copyDiagnostics() { Diagnostics.copyToClipboard(store: store) }

    func saveProfileDialog() {
        guard let name = promptForProfileName() else { return }
        controller.saveProfile(name)
        var profiles = ProfileStore.load()
        let s = store.settings.get()
        profiles.profiles[name]?[Self.profileWarmthKey] = s.warmthOn ? max(0.001, s.warmth) : 0
        profiles.save()
        reloadProfiles()
    }
}

