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
    /// Set while the panel opens with a greeting (a launch by hand); cleared
    /// to lift it away.
    @Published var greeting: Greeting.Words?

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
    func warmWindow(_ s: Settings) -> (from: Int, to: Int) {
        switch s.warmthSchedule {
        case .always: return (0, 0)
        case .custom: return (s.warmFrom, s.warmTo)
        }
    }

    func effectiveWarmth(at date: Date = Date()) -> Float {
        let s = store.settings.get()
        guard s.warmthOn else { return 0 }
        guard s.warmthSchedule != .always else { return s.warmth }
        let window = warmWindow(s)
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
    /// Any jump glides: `animated` changes (the switch, a preset, a shortcut)
    /// and any change bigger than a few percent, such as a click further along
    /// the slider. The small steps of a drag and the schedule's own
    /// minute-by-minute steps are painted directly. Anything that arrives while
    /// a glide is running becomes its new target, so a click followed by a drag
    /// stays one smooth movement.
    func applyWarmth(force: Bool = false, animated: Bool = false) {
        let target = effectiveWarmth()
        fadeTarget = target
        if fadeTimer != nil, !force { return }   // already gliding: it follows the new target
        // A jump (a click along the slider, a preset, the switch) glides there;
        // the small steps of a drag or a schedule tick are painted as they come.
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // (No change at all is never a glide: nothing gets repainted.)
        guard !force, !reduce, abs(target - warmthNow) > 0.001,
              animated || abs(target - warmthNow) > 0.03 else {
            fadeTimer?.invalidate()
            fadeTimer = nil
            guard force || abs(target - warmthNow) > 0.001 else { return }
            warmthNow = target
            tintNow = Warmth.rgb(target)
            controller.setWarmth(tint: tintNow)
            return
        }
        var last = Date()
        // `.common`, so the glide keeps running while a control is tracking.
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let now = Date(), dt = now.timeIntervalSince(last)
            last = now
            // The level (the slider's handle) and the colour glide side by side;
            // the screen is painted from the colour, so it changes evenly.
            let level = Warmth.chase(self.warmthNow, to: self.fadeTarget, dt: dt)
            let goal = Warmth.rgb(self.fadeTarget)
            self.tintNow = Warmth.chase(self.tintNow, to: goal, dt: dt)
            self.warmthNow = level
            self.controller.setWarmth(tint: self.tintNow)
            if level == self.fadeTarget, self.tintNow == goal {
                timer.invalidate()
                self.fadeTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
    }

    private var fadeTimer: Timer?
    /// The colour last painted, where a glide starts from.
    private var tintNow = Warmth.RGB.neutral
    private var fadeTarget: Float = 0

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
            // (Under 0.1 covers the last key step down too, which leaves 1/16 behind.)
            if on, $0.warmth < 0.1 { $0.warmth = Warmth.level(kelvin: 3400) }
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
    /// Pressing the slider while warmth is off is the one touch that isn't a
    /// continuation of anything: the screen would jump from neutral to
    /// wherever the press landed, so that first step fades in like the switch.
    func setWarmthLevel(_ level: Float, animated: Bool = false) {
        let fromOff = !store.settings.get().warmthOn
        updateSettings { $0.warmth = min(1, max(0, level)); $0.warmthOn = true }
        holdManualChange()
        applyWarmth(animated: animated || fromOff)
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

    /// The level the warmth keys and the indicator work from: what's on the
    /// screen, so with a schedule a press steps from where the fade is, not
    /// from the slider's level (0 by day: cooler does nothing, warmer starts low).
    var keyWarmth: Float { effectiveWarmth() }

    /// The brightness keys with the warmth modifier, or the indicator dragged
    /// while it shows warmth. Reaching 0 turns warmth off. Returns the level set.
    @discardableResult
    func setKeyWarmth(_ level: Float) -> Float {
        let to = min(1, max(0, level))
        guard to > 0.001 else {
            // Only a screen that was warm turns off: a cooler press by day
            // leaves the schedule alone.
            if store.settings.get().warmthOn, keyWarmth > 0.001 { setWarmthOn(false) }
            return 0
        }
        setWarmthLevel(to)
        return to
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
        applyWarmth()
    }

    func setWarmTimes(from: Int, to: Int) {
        updateSettings { $0.warmFrom = from; $0.warmTo = to }
        holdUntil = nil
        applyWarmth()
    }

    /// What the panel says while warmth is on but waiting for its window.
    var warmStartText: String {
        let window = warmWindow(settings)
        guard window.from != window.to else { return "Never" }   // equal times are an empty window
        return String(format: "From %02d:%02d", window.from / 60, window.from % 60)
    }

    /// Which Settings page to show next time it opens ("displays"), if any.
    @Published var requestedSettingsPage: String?
    /// A setting to point at once its page is showing ("subZero").
    @Published var spotlightSetting: String?

    func setFlickerFree(_ on: Bool) {
        controller.setFlickerFree(on)
        settings = store.settings.get()
    }

    func setPresetHotkeys(_ on: Bool) {
        updateSettings { $0.presetHotkeys = on }
        applyPresetHotkeys(settings)
    }

    func setPresetModifiers(_ modifiers: PresetModifiers) {
        updateSettings { $0.presetModifiers = modifiers }
        applyPresetHotkeys(settings)
    }

    /// Re-registers the preset shortcuts to match `s`.
    func applyPresetHotkeys(_ s: Settings) {
        hotkeys?.setEnabled(s.presetHotkeys, modifiers: s.presetModifiers)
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

