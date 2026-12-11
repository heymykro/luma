import CoreGraphics
import Foundation

/// Applies brightness through the right backend and owns the display rescan.
/// Pure engine: no AppKit except the main-thread hop for NSScreen names.
final class BrightnessController {
    let store: Store
    let ddc: DDCWorker
    /// Orders every state-changing hardware side effect. Callers arrive from
    /// the main thread, the key queue, menu actions, rescans, and DDC replies;
    /// generation checks protect the cache, but without this gate an older
    /// call could still reach the physical display after a newer one.
    private let effectsLock = NSRecursiveLock()
    /// Rescans (launch, hotplug, manual, wake) run one-at-a-time here so a
    /// slow DDC refresh can't be overtaken by a newer one installing stale data.
    private let rescanQueue = DispatchQueue(label: "luma.rescan")
    private struct RescanState {
        var running = false
        var requested = false
        var removed: Set<CGDirectDisplayID> = []
    }
    private let rescanState = Locked(RescanState())

    /// A key press doesn't jump the screen to its new level: the output eases
    /// there over `glideDuration`, as the built-in panel does under macOS's
    /// own keys. Only the *output* glides. The display's logical level in the
    /// store is the target from the first moment, so the HUD, the sliders,
    /// saved levels and the next key press all work from where the screen is
    /// going, never from a frame on the way.
    ///
    /// Backends Luma writes synchronously glide (.apple, .gamma, and the gamma
    /// half of sub-zero). DDC does not: each write there is a slow, verified
    /// I2C exchange that the worker already coalesces, and a train of
    /// intermediate values would only queue up behind a held key.
    private struct Glide {
        let backend: Backend
        let from: Float
        let to: Float
        let began: DispatchTime
        /// The write that owns the display. A newer write of any kind bumps
        /// the display's generation, and this glide stops.
        let generation: UInt64
        /// The last level actually written, for sub-zero's gamma hand-over.
        var wrote: Float
    }
    /// Guarded by `effectsLock`, like every other hardware side effect.
    private var glides: [CGDirectDisplayID: Glide] = [:]
    private let glideQueue = DispatchQueue(label: "luma.glide", qos: .userInteractive)
    static let glideDuration: TimeInterval = 0.2
    static let glideFrame: TimeInterval = 1.0 / 60
    /// Below this a step is finer than a frame of glide would be; write it.
    static let glideThreshold: Float = 0.004

    /// Where a glide is at `progress` (0...1): quick away, soft landing.
    static func glideLevel(from: Float, to: Float, progress: Double) -> Float {
        let p = Float(min(1, max(0, progress)))
        guard p < 1 else { return to }   // land on the level itself, not a rounding of it
        let eased = 1 - (1 - p) * (1 - p) * (1 - p)
        return from + (to - from) * eased
    }

    init(store: Store, ddc: DDCWorker) {
        self.store = store
        self.ddc = ddc
        ddc.onWriteResult = { [weak self] id, generation, logical, ok, observed in
            self?.settle(id: id, generation: generation, logical: logical,
                         ok: ok, observedHardware: observed)
        }
    }

    private func withEffects<Result>(_ body: () -> Result) -> Result {
        effectsLock.lock()
        defer { effectsLock.unlock() }
        return body()
    }

    /// Serialized rescan entry point — every trigger routes through here.
    func scheduleRescan(removedIDs: Set<CGDirectDisplayID> = []) {
        let start = rescanState.withLock { state -> Bool in
            state.requested = true
            state.removed.formUnion(removedIDs)
            guard !state.running else { return false }
            state.running = true
            return true
        }
        if start { rescanQueue.async { [weak self] in self?.drainRescans() } }
    }

    private func drainRescans() {
        while true {
            let removed = rescanState.withLock { state -> Set<CGDirectDisplayID>? in
                guard state.requested else {
                    state.running = false
                    return nil
                }
                state.requested = false
                defer { state.removed.removeAll() }
                return state.removed
            }
            guard let removed else { return }
            rescanDisplays(removedIDs: removed)
        }
    }

    /// After wake, DDC panels may have reset to factory brightness with no CG
    /// remove event — force restore-on-reconnect for every DDC display so their
    /// saved level is re-applied (and handles rebuilt) before the user notices.
    func healAfterWake() {
        // Deliberately late. The DDC channel stays unresponsive for seconds
        // after wake, so healing immediately spends all three write attempts
        // into a dead bus, loses the restore, and flags healthy monitors as
        // failed. The dead window runs from seconds to tens of seconds
        // depending on the panel, so this errs late.
        rescanQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            let ddcIDs = Set(self.store.displays.get().filter { $0.backend == .ddc }.map(\.id))
            Log.note("wake: healing \(ddcIDs.count) DDC display(s)")
            self.rescanDisplays(removedIDs: ddcIDs)
        }
    }

    // MARK: - Apply

    /// Set one display; returns the value actually applied.
    @discardableResult
    func apply(id: CGDirectDisplayID, value rawValue: Float) -> Float {
        withEffects { applySerialized(id: id, value: rawValue, glide: false) }
    }

    /// One synchronous hardware write of a logical level, for the backends
    /// Luma writes directly. `previous` is the level the output is leaving.
    private func writeNow(id: CGDirectDisplayID, backend: Backend, value: Float,
                          previous: Float, subZero: Bool) -> Bool {
        switch backend {
        case .apple:
            let mapped = subZero ? Self.splitSubZero(value) : (value, Float(1))
            if subZero {
                let gammaOK = mapped.1 < 1
                    ? GammaDimmer.set(id, factor: mapped.1)
                    : (previous < Self.subZeroTail ? GammaDimmer.clear(id) : true)
                guard gammaOK else { return false }
            }
            let ok = AppleBrightness.set(id, mapped.0)
            if !ok { Log.note("apple set failed for display \(id)") }
            return ok
        case .gamma:
            return GammaDimmer.set(id, factor: GammaDimmer.floor + value * (1 - GammaDimmer.floor))
        case .ddc, .none:
            return false
        }
    }

    /// The level a display's output is at right now if it is mid-glide.
    private func glidePosition(_ id: CGDirectDisplayID) -> Float? {
        guard let glide = glides[id] else { return nil }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- glide.began.uptimeNanoseconds) / 1e9
        return Self.glideLevel(from: glide.from, to: glide.to, progress: elapsed / Self.glideDuration)
    }

    /// Land every glide on its target now. For the paths that are about to
    /// read the hardware back or reinterpret levels, and so need the output
    /// to be where the store says it is.
    private func finishGlides() {
        let subZero = store.settings.get().subZero
        for (id, glide) in glides {
            glides[id] = nil
            guard let display = store.displays.get().first(where: { $0.id == id }),
                  display.writeGen == glide.generation, display.backend == glide.backend,
                  !display.excluded else { continue }
            _ = writeNow(id: id, backend: glide.backend, value: glide.to,
                         previous: glide.wrote, subZero: subZero)
        }
    }

    private func glideTick(_ id: CGDirectDisplayID, generation: UInt64) {
        let more = withEffects { () -> Bool in
            // A tick belongs to the glide that scheduled it. If a newer glide
            // has taken the display, that one runs its own chain: this one
            // ends here and leaves the newer glide alone.
            guard var glide = glides[id], glide.generation == generation else { return false }
            // Anything that took the display over since (a drag, a newer key
            // press, an exclusion, a reclassified backend) ends this glide
            // where it is; the newer writer has already set the output.
            guard let display = store.displays.get().first(where: { $0.id == id }),
                  display.writeGen == glide.generation, display.backend == glide.backend,
                  !display.excluded else {
                glides[id] = nil
                return false
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds &- glide.began.uptimeNanoseconds) / 1e9
            let progress = elapsed / Self.glideDuration
            let level = progress >= 1 ? glide.to
                : Self.glideLevel(from: glide.from, to: glide.to, progress: progress)
            _ = writeNow(id: id, backend: glide.backend, value: level, previous: glide.wrote,
                         subZero: store.settings.get().subZero)
            if progress >= 1 {
                glides[id] = nil
                return false
            }
            glide.wrote = level
            glides[id] = glide
            return true
        }
        guard more else { return }
        glideQueue.asyncAfter(deadline: .now() + Self.glideFrame) { [weak self] in
            self?.glideTick(id, generation: generation)
        }
    }

    /// `start`: where the output is known to be, when the caller has just read
    /// it back from the hardware and it differs from the store's level.
    private func applySerialized(id: CGDirectDisplayID, value rawValue: Float, glide: Bool,
                                 start: Float? = nil) -> Float {
        refreshAppleBackend(id: id)
        let value = min(max(rawValue, 0), 1)
        let subZero = store.settings.get().subZero
        let plan = store.displays.withLock { list -> (Backend, UInt64, Float)? in
            guard let i = list.firstIndex(where: { $0.id == id }),
                  !list[i].excluded, list[i].backend != .none else { return nil }
            let previous = list[i].brightness
            list[i].writeGen &+= 1
            list[i].brightness = value
            list[i].writePending = true
            list[i].writeFailed = false
            return (list[i].backend, list[i].writeGen, previous)
        }
        guard let (backend, generation, previous) = plan else {
            return store.displays.get().first(where: { $0.id == id })?.brightness ?? value
        }
        // This write owns the output from here. A glide still running towards
        // an older level stops, and a new one starts from where that one was.
        // Two different "previous" levels. `from` is where the output visibly
        // is, which is where a glide must start: mid-glide that is the clock's
        // position, otherwise the caller's fresh hardware reading, otherwise
        // the store. `leaving` is the last level Luma actually wrote, which is
        // what the gamma table was last set for and so what decides sub-zero's
        // hand-over: the tick that would have cleared the dim on the way up
        // may not have run yet. Taking the lower errs towards one extra clear.
        let running = glides[id].flatMap { $0.backend == backend ? $0 : nil }
        let from = (running != nil ? glidePosition(id) : nil) ?? start ?? previous
        let leaving = min(previous, running?.wrote ?? previous)
        glides[id] = nil

        switch backend {
        case .ddc:
            let mapped = subZero ? Self.splitSubZero(value) : (value, Float(1))
            if subZero {
                let gammaOK = mapped.1 < 1
                    ? GammaDimmer.set(id, factor: mapped.1)
                    : (previous < Self.subZeroTail ? GammaDimmer.clear(id) : true)
                guard gammaOK else {
                    settle(id: id, generation: generation, logical: value, ok: false)
                    return confirmedLevel(for: id, fallback: value)
                }
            }
            ddc.set(id, hardware: mapped.0, logical: value, generation: generation)
        case .apple, .gamma:
            // The first frame is written here and now, so a failure is still
            // reported to the caller synchronously; the rest follow off-thread.
            let glides = glide && abs(value - from) > Self.glideThreshold
            let first = glides
                ? Self.glideLevel(from: from, to: value, progress: Self.glideFrame / Self.glideDuration)
                : value
            let ok = writeNow(id: id, backend: backend, value: first, previous: leaving, subZero: subZero)
            settle(id: id, generation: generation, logical: value, ok: ok)
            if ok, glides {
                self.glides[id] = Glide(backend: backend, from: from, to: value, began: .now(),
                                        generation: generation, wrote: first)
                glideQueue.asyncAfter(deadline: .now() + Self.glideFrame) { [weak self] in
                    self?.glideTick(id, generation: generation)
                }
            }
        case .none:
            break
        }
        return store.displays.get().first(where: { $0.id == id })?.brightness ?? value
    }

    /// Settle only the write that still owns the display. A late DDC callback
    /// from an older coalesced value must not overwrite a newer drag/key step.
    private func settle(id: CGDirectDisplayID, generation: UInt64, logical: Float,
                        ok: Bool, observedHardware: Float? = nil) {
        withEffects {
            settleSerialized(id: id, generation: generation, logical: logical,
                             ok: ok, observedHardware: observedHardware)
        }
    }

    private func settleSerialized(id: CGDirectDisplayID, generation: UInt64,
                                  logical: Float, ok: Bool, observedHardware: Float?) {
        var saved: (String, Float, Backend)?
        var rollback: (Backend, Float)?
        var notifyAsync = false
        let subZero = store.settings.get().subZero
        let changed = store.displays.withLock { list -> Bool in
            guard let i = list.firstIndex(where: { $0.id == id }),
                  list[i].writeGen == generation else { return false }
            list[i].writePending = false
            list[i].writeFailed = !ok
            notifyAsync = list[i].backend == .ddc
            if ok {
                list[i].brightness = logical
                list[i].confirmedBrightness = logical
                if let uuid = list[i].uuid { saved = (uuid, logical, list[i].backend) }
            } else if list[i].backend == .ddc, let observedHardware {
                // A coalesced intermediate sample may have landed before the
                // final target failed. Reuse verification's last real reading;
                // an extra worker read here would delay any newly queued write.
                let observed = Self.logicalLevel(
                    backlight: observedHardware, previous: logical, subZero: subZero
                )
                list[i].brightness = observed
                list[i].confirmedBrightness = observed
                if let uuid = list[i].uuid { saved = (uuid, observed, list[i].backend) }
                rollback = (list[i].backend, observed)
            } else {
                list[i].brightness = list[i].confirmedBrightness
                rollback = (list[i].backend, list[i].confirmedBrightness)
            }
            return true
        }
        guard changed else { return }
        if let (uuid, level, backend) = saved {
            store.rememberLevel(uuid: uuid, value: level, backend: backend)
        }
        if let (backend, level) = rollback { restoreGamma(id: id, backend: backend, logical: level) }
        if notifyAsync { store.notifyChanged() }
    }

    private func confirmedLevel(for id: CGDirectDisplayID, fallback: Float) -> Float {
        store.displays.get().first(where: { $0.id == id })?.confirmedBrightness ?? fallback
    }

    private func restoreGamma(id: CGDirectDisplayID, backend: Backend, logical: Float) {
        switch backend {
        case .gamma:
            GammaDimmer.set(id, factor: GammaDimmer.floor + logical * (1 - GammaDimmer.floor))
        case .apple, .ddc:
            guard store.settings.get().subZero else { return }
            let gamma = Self.splitSubZero(logical).gamma
            if gamma < 1 { GammaDimmer.set(id, factor: gamma) } else { GammaDimmer.clear(id) }
        default:
            break
        }
    }

    /// Slider → (hardware backlight, gamma factor) when sub-zero is on. The
    /// top 70% of travel is the backlight range; the bottom 30% parks the
    /// backlight at its floor and dims further in software.
    static let subZeroTail: Float = 0.30

    static func splitSubZero(_ raw: Float) -> (backlight: Float, gamma: Float) {
        let v = min(max(raw, 0), 1)
        let tail = subZeroTail
        if v >= tail { return ((v - tail) / (1 - tail), 1) }
        return (0, GammaDimmer.floor + (v / tail) * (1 - GammaDimmer.floor))
    }

    /// Convert a hardware reading back into slider space. At hardware zero the
    /// gamma tail is ambiguous, so retain a known tail value rather than
    /// erasing it during polling.
    static func logicalLevel(backlight raw: Float, previous: Float? = nil,
                             subZero: Bool) -> Float {
        let backlight = min(max(raw, 0), 1)
        guard subZero else { return backlight }
        if backlight > 0.001 { return subZeroTail + backlight * (1 - subZeroTail) }
        if let previous, previous < subZeroTail { return previous }
        return subZeroTail
    }

    /// Toggle the mapping without moving the hardware backlight. Slider values
    /// are translated once; subsequent reads/writes remain in logical space.
    func setSubZero(_ enabled: Bool) {
        withEffects { setSubZeroSerialized(enabled) }
    }

    private func setSubZeroSerialized(_ enabled: Bool) {
        var settings = store.settings.get()
        guard settings.subZero != enabled else { return }
        finishGlides()   // the conversion below assumes the backlight is at its level
        var immediateLevels: [String: SavedLevel] = [:]
        var pendingTargets: [(CGDirectDisplayID, Float)] = []
        var gammaToClear: [CGDirectDisplayID] = []
        store.displays.withLock { list in
            for i in list.indices where list[i].backend == .apple || list[i].backend == .ddc {
                let previousBrightness = list[i].brightness
                let wasPending = list[i].writePending
                let convert: (Float) -> Float = enabled
                    ? { Self.logicalLevel(backlight: $0, subZero: true) }
                    : { Self.splitSubZero($0).backlight }
                list[i].brightness = convert(list[i].brightness)
                list[i].confirmedBrightness = convert(list[i].confirmedBrightness)
                list[i].writeGen &+= 1 // invalidate any old asynchronous DDC result
                list[i].writePending = false
                if list[i].backend == .ddc, wasPending { ddc.cancel(list[i].id) }
                if wasPending { pendingTargets.append((list[i].id, list[i].brightness)) }
                if !enabled, previousBrightness < Self.subZeroTail {
                    gammaToClear.append(list[i].id)
                }
                if let uuid = list[i].uuid {
                    immediateLevels[uuid] = SavedLevel(
                        value: list[i].confirmedBrightness,
                        space: enabled ? .subZero : .hardware
                    )
                }
            }
        }
        settings.subZero = enabled
        store.updateSettings(settings)
        // The converted confirmed values describe the same physical state in
        // the new coordinate space. Persist them before any asynchronous DDC
        // retry so a quit or failed write cannot resurrect the old mapping.
        store.rememberLevelsImmediately(immediateLevels)
        for id in gammaToClear { GammaDimmer.clear(id) }
        // Settled hardware already has the right backlight and needs no rewrite.
        // Only replace an old pending DDC command in the new generation.
        for (id, target) in pendingTargets { apply(id: id, value: target) }
        store.notifyChanged()
    }

    /// One path for exclusion semantics: invalidate pending writes, restore
    /// Luma-owned gamma, and rescan when a display becomes managed again.
    func setExcluded(id: CGDirectDisplayID, excluded: Bool) {
        withEffects { setExcludedSerialized(id: id, excluded: excluded) }
    }

    private func setExcludedSerialized(id: CGDirectDisplayID, excluded: Bool) {
        finishGlides()   // "excluded means untouched" starts from a settled level
        guard let display = store.displays.get().first(where: { $0.id == id }),
              let uuid = display.uuid else { return }
        var settings = store.settings.get()
        settings.excluded.removeAll { $0 == uuid }
        if excluded { settings.excluded.append(uuid) }
        if excluded {
            if display.backend == .ddc { ddc.cancel(id) }
            store.displays.withLock { list in
                guard let i = list.firstIndex(where: { $0.id == id }) else { return }
                list[i].writeGen &+= 1
                list[i].writePending = false
                list[i].brightness = list[i].confirmedBrightness
            }
            // Excluded means untouched: no dim and no warmth tint either.
            if display.builtin, display.backend == .gamma, settings.flickerFree {
                handBackPinnedBacklight(only: id)
            }
            GammaDimmer.release(id)
        }
        store.updateSettings(settings)
        if !excluded { scheduleRescan() }
    }

    // MARK: - Profiles

    /// Snapshot every controllable display's current level under `name`.
    func saveProfile(_ name: String) {
        var profiles = ProfileStore.load()
        let subZero = store.settings.get().subZero
        var snapshot: [String: SavedLevel] = [:]
        for d in self.store.displays.get() where !d.excluded && d.backend != .none {
            guard let uuid = d.uuid else { continue }
            let space: SavedLevelSpace = (d.backend == .apple || d.backend == .ddc)
                ? (subZero ? .subZero : .hardware)
                : .gamma
            snapshot[uuid] = SavedLevel(value: d.confirmedBrightness, space: space)
        }
        profiles.profiles[name] = ConfigFiles.encodeSavedLevels(snapshot)
        profiles.save()
        Log.note("profile saved (\(snapshot.count) displays)")
    }

    func deleteProfile(_ name: String) {
        var store = ProfileStore.load()
        store.profiles[name] = nil
        store.save()
    }

    /// Apply a saved profile by name; returns false if it doesn't exist.
    @discardableResult
    func applyProfile(_ name: String) -> Bool {
        withEffects {
            var profiles = ProfileStore.load()
            guard let raw = profiles.profiles[name] else { return false }
            var snapshot = ConfigFiles.decodeSavedLevels(raw)
            let subZero = store.settings.get().subZero
            var metadataChanged = false
            for d in store.displays.get() where !d.excluded && d.backend != .none {
                refreshAppleBackend(id: d.id)
                guard let d = store.displays.get().first(where: { $0.id == d.id }) else { continue }
                guard let uuid = d.uuid, var entry = snapshot[uuid] else { continue }
                let original = entry
                let level = entry.resolve(for: d.backend, subZero: subZero)
                if entry != original {
                    snapshot[uuid] = entry
                    metadataChanged = true
                }
                apply(id: d.id, value: level)
            }
            if metadataChanged {
                profiles.profiles[name] = ConfigFiles.encodeSavedLevels(snapshot)
                profiles.save()
            }
            store.notifyChanged()
            Log.note("profile applied")
            return true
        }
    }

    /// Set every non-excluded display and notify the UI (tray/preset paths).
    func applyAll(value: Float) {
        withEffects {
            let ids = store.displays.get()
                .filter { !$0.excluded && $0.backend != .none }
                .map(\.id)
            for id in ids { apply(id: id, value: value) }
            store.notifyChanged()
        }
    }

    /// What the tap should do with a brightness key.
    enum KeyRoute: Equatable {
        /// Luma has a display to change: consume the key and adjust.
        case adjust
        /// Nothing for Luma to change, and macOS's own handling lands on the
        /// right display: hand the key back.
        case passThrough
        /// Nothing for Luma to change, and macOS would change a *different*
        /// display than the one the user is pointing at: drop the key.
        case swallow
    }

    /// Runs inside the event-tap callback: lock-free reads of cached state and
    /// the event's own location only, no WindowServer or hardware calls.
    func keyRoute(invertRouting: Bool, at location: CGPoint) -> KeyRoute {
        var mode = store.settings.get().keyMode
        if invertRouting { mode = mode == .all ? .underMouse : .all }
        return Self.keyRoute(
            displays: store.displays.get(), underPointer: mode == .underMouse,
            pointerDisplay: mode == .underMouse ? DisplayManager.display(at: location) : nil)
    }

    /// The decision itself, pure so it can be tested. macOS sends a brightness
    /// key it receives to the built-in panel, so passing through is right
    /// whenever that is also where the user means: always in "all displays"
    /// routing, and in "under pointer" routing when the pointer is on the
    /// built-in (excluded from Luma, or with no backend of ours). An external
    /// display Luma can't or mustn't change swallows the key instead, or
    /// macOS would dim the built-in while the user points somewhere else.
    /// macOS's keys also drive an attached Apple display (Studio Display, XDR)
    /// on a desktop Mac or with the lid closed, so that counts as somewhere
    /// else too; an excluded Apple display keeps backend .apple, so it counts
    /// as well. When the target is the only such display, macOS changes the
    /// very display the user points at, so the key goes back. With none at
    /// all (or before the first scan lands) there is nothing to protect.
    static func keyRoute(displays: [DisplayInfo], underPointer: Bool,
                         pointerDisplay: CGDirectDisplayID?) -> KeyRoute {
        guard underPointer else {
            return displays.contains { $0.backend != .none && !$0.excluded } ? .adjust : .passThrough
        }
        let target = displays.first { $0.id == pointerDisplay }
        if let target, target.backend != .none, !target.excluded { return .adjust }
        if target?.builtin == true { return .passThrough }
        let native = displays.filter { $0.builtin || $0.backend == .apple }
        if let target, native.count == 1, native[0].id == target.id { return .passThrough }
        return native.isEmpty ? .passThrough : .swallow
    }

    /// Step targets per the routing mode (keys/knob/scroll path).
    /// Returns the value applied to the last target, for the HUD.
    /// `glide: false` is for a continuous gesture (dragging the HUD), which
    /// should track the pointer like a slider instead of easing after it.
    func adjust(delta: Float, invertRouting: Bool, glide: Bool = true) -> Float? {
        withEffects { adjustSerialized(delta: delta, invertRouting: invertRouting, glide: glide) }
    }

    private func adjustSerialized(delta: Float, invertRouting: Bool, glide: Bool) -> Float? {
        var mode = store.settings.get().keyMode
        if invertRouting {
            mode = mode == .all ? .underMouse : .all
        }
        let underMouse = DisplayManager.displayUnderMouse()
        let targets = store.displays.get()
            .filter { $0.backend != .none && !$0.excluded }
            .filter { mode == .all || $0.id == underMouse }
        let subZero = store.settings.get().subZero

        var hudValue: Float?
        for display in targets {
            refreshAppleBackend(id: display.id)
            guard let display = store.displays.get().first(where: { $0.id == display.id }) else { continue }
            // Apple brightness can drift behind us. Convert its raw backlight
            // reading into logical slider space before applying the step.
            // Mid-glide the hardware reads somewhere on the way, so the step
            // is taken from the level it is heading for: a held key still
            // moves one full step per press.
            let current: Float
            if glides[display.id] == nil, display.backend == .apple,
               let hardware = AppleBrightness.get(display.id) {
                current = Self.logicalLevel(backlight: hardware,
                                            previous: display.brightness,
                                            subZero: subZero)
            } else {
                current = display.brightness
            }
            let value = min(max(current + delta, 0), 1)
            // `current` is where the screen really is (a fresh reading, when
            // there was one): start the glide there, not from a stale store level.
            hudValue = applySerialized(id: display.id, value: value, glide: glide, start: current)
        }
        if hudValue != nil { store.notifyChanged() }
        return hudValue
    }

    // MARK: - Rescan

    /// Rebuild the display list (topology + backends + brightness) and notify
    /// the UI. Call from a background thread: it round-trips to the main
    /// thread for NSScreen names and blocks on the DDC worker for reads.
    ///
    /// `removedIDs`: displays that got a REMOVE/DISABLED reconfiguration event
    /// in the batch that triggered this rescan — treated as reconnects for
    /// brightness restore even when the id survived the debounce window.
    func rescanDisplays(removedIDs: Set<CGDirectDisplayID> = [], retryOnTimeout: Bool = true,
                        appleRetries: Int = 5, ddcRetries: Int = 5) {
        // Boxed so a late main-thread write (if the 3s wait times out under a
        // launch-time main-thread stall) lands harmlessly instead of racing
        // the read below.
        let namesBox = Locked<[CGDirectDisplayID: String]>([:])
        let namesReady = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            namesBox.set(DisplayManager.names())
            namesReady.signal()
        }
        _ = namesReady.wait(timeout: .now() + 3)
        let names = namesBox.get()

        // Snapshot write generations so slider/key writes that land while the
        // (slow, seconds-long) DDC refresh is in flight aren't clobbered by
        // the stale values the refresh read before them.
        // Land glides with the snapshot: the Apple backlight read further down
        // would otherwise catch a frame on the way and install it as the
        // level. A glide started after this bumps writeGen and is handled as
        // a write that raced the rescan.
        let stateSnapshot = withEffects { () -> [DisplayInfo] in
            finishGlides()
            return store.displays.get()
        }
        let genSnapshot = Dictionary(
            uniqueKeysWithValues: stateSnapshot.map { ($0.id, $0.writeGen) }
        )
        let previous = Dictionary(
            uniqueKeysWithValues: stateSnapshot.map { ($0.id, $0) }
        )
        let settings = store.settings.get()
        let excludedUUIDs = settings.excluded

        // Mirror-set members are kept, not filtered out: a mirrored panel is
        // still a physical panel with its own backlight, and dropping it left
        // it invisible and uncontrollable (mirror a laptop to a TV and its
        // brightness was unreachable). Every member is driven; only software
        // dimming is disqualified below.
        let candidateIDs = DisplayManager.activeDisplayIDs()
        let nonAppleIDs = candidateIDs.filter { DisplayManager.vendor($0) != DisplayManager.appleVendorID }
        guard let ddcLevels = ddc.refreshSync(ids: nonAppleIDs, reconnected: removedIDs) else {
            if retryOnTimeout {
                rescanQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.rescanDisplays(removedIDs: removedIDs, retryOnTimeout: false,
                                         appleRetries: appleRetries, ddcRetries: ddcRetries)
                }
            }
            return
        }

        // Displays that left take their cached gamma state with them.
        GammaDimmer.forget(Set(previous.keys).subtracting(candidateIDs))

        var list: [DisplayInfo] = []
        var restore: [(id: CGDirectDisplayID, level: Float, generation: UInt64?)] = []
        var retryDDCRead = false
        /// New displays kept on DDC through a dead bus; restored once a read lands.
        var retryIDs: Set<CGDirectDisplayID> = []
        /// Built-in displays to pin for flicker-free, once the install accepts them.
        var pinIntent: Set<CGDirectDisplayID> = []
        /// A level may only seed the software backend if it already is a
        /// gamma-domain level. Carrying a hardware level across would dim in
        /// software on top of a backlight that is still at that level.
        func softwareStart(_ id: CGDirectDisplayID, saved: Float?) -> Float {
            if let prior = previous[id] { return prior.backend == .gamma ? prior.brightness : 1.0 }
            return saved ?? 1.0
        }
        for id in candidateIDs {
            let uuid = DisplayManager.stableUUID(id)
            let excluded = uuid.map { excludedUUIDs.contains($0) } ?? false
            let builtin = DisplayManager.isBuiltin(id)
            let storedSpace = uuid.flatMap { store.savedLevelSpace(uuid: $0) }
            // Strict vendor guard: on macOS 15+ DisplayServices "works" on
            // non-Apple HDR displays but drives the SDR-peak slider, not the
            // backlight.
            let apple = builtin
                || (DisplayManager.vendor(id) == DisplayManager.appleVendorID
                    && (AppleBrightness.canChange(id) || AppleBrightness.get(id) != nil))

            var backend: Backend
            var brightness: Float
            var saved: Float?
            // Flicker-free needs a working gamma table (not a mirror slave,
            // not a display that refuses one) before the backlight is pinned,
            // and reads the live setting: this scan may have started before
            // the user switched it off.
            let flickerFree = apple && builtin && !excluded && settings.flickerFree
                && store.settings.get().flickerFree && !mirrorSlave(id)
                && softwareBackend(id, previous: previous[id]?.backend) == .gamma
            if flickerFree {
                // All dimming moves to the gamma table; the backlight is
                // pinned at full power (no PWM duty cycle to strobe) only
                // once the install below has accepted this classification.
                pinIntent.insert(id)
                backend = .gamma
                if storedSpace == .gamma {
                    saved = uuid.flatMap {
                        store.savedLevel(uuid: $0, backend: backend, subZero: settings.subZero)
                    }
                }
                if let prior = previous[id] {
                    // The level carried over is a backlight fraction, so that
                    // handing it back later writes the same backlight.
                    brightness = (prior.backend == .apple && settings.subZero)
                        ? Self.splitSubZero(prior.brightness).backlight
                        : prior.brightness
                } else {
                    brightness = saved ?? AppleBrightness.get(id) ?? 1.0
                }
            } else if apple {
                backend = .apple
                saved = uuid.flatMap {
                    store.savedLevel(uuid: $0, backend: backend, subZero: settings.subZero)
                }
                let prior = previous[id]
                // Was pinned by flicker-free and is leaving it inside this
                // scan (setting off, mirror slave): give the level back to
                // the backlight before reading it, or it reads the pinned 100%.
                if builtin, let prior, prior.backend == .gamma, !prior.excluded {
                    AppleBrightness.set(id, max(prior.brightness, Self.handBackFloor))
                }
                let hardware = AppleBrightness.get(id) ?? 0.5
                brightness = Self.logicalLevel(
                    backlight: hardware,
                    previous: prior == nil ? saved : (prior?.backend == .apple ? prior?.brightness : nil),
                    subZero: settings.subZero
                )
            } else if let level = ddcLevels[id], let value = level {
                backend = .ddc
                saved = uuid.flatMap {
                    store.savedLevel(uuid: $0, backend: backend, subZero: settings.subZero)
                }
                brightness = Self.logicalLevel(
                    backlight: value,
                    previous: previous[id]?.brightness ?? saved,
                    subZero: settings.subZero
                )
            } else if mirrorSlave(id) {
                // Gamma belongs to whichever display actually renders; on a
                // mirror slave it either no-ops or double-dims the master's
                // output. With no DDC path there is nothing honest to offer.
                backend = .none
                brightness = previous[id]?.brightness ?? 1.0
            } else if ddcLevels[id] != nil {
                // Enumerated but never answered a read — DDC switched off in
                // the OSD, or a panel that only pretends to speak it. I2C ACKs
                // the writes either way, so a write looks like it worked while
                // nothing moves; software dimming actually changes the picture.
                // ponytail: costs a true write-only DDC panel its hardware
                // backlight; revisit if one shows up (verify with a read-back).
                // A display seen for the first time this session with a
                // hardware-space saved level also answered reads before.
                let knownDDC = previous[id]?.backend == .ddc
                    || (previous[id] == nil && (storedSpace == .hardware || storedSpace == .subZero))
                if knownDDC, !excluded, ddcRetries > 0 {
                    // A dead bus after wake or an unlucky burst, not a
                    // DDC-less panel. Keep hardware control and look again.
                    backend = .ddc
                    retryDDCRead = true
                    if previous[id] == nil {
                        saved = uuid.flatMap {
                            store.savedLevel(uuid: $0, backend: .ddc, subZero: settings.subZero)
                        }
                        retryIDs.insert(id)
                    }
                    brightness = previous[id]?.brightness ?? saved ?? 1.0
                } else {
                    backend = excluded ? (previous[id]?.backend ?? .none)
                        : softwareBackend(id, previous: previous[id]?.backend)
                    if storedSpace == .gamma {
                        saved = uuid.flatMap {
                            store.savedLevel(uuid: $0, backend: backend, subZero: settings.subZero)
                        }
                    }
                    brightness = softwareStart(id, saved: saved)
                    Log.note("display \(id): DDC enumerated but reads fail — using software dimming")
                }
            } else {
                // No hardware path — controllable in software via gamma, if
                // this display accepts a transfer table at all.
                backend = excluded ? (previous[id]?.backend ?? .none)
                    : softwareBackend(id, previous: previous[id]?.backend)
                // Only a gamma-domain saved level may seed software dimming;
                // resolving any other would also re-tag it as gamma for good.
                if storedSpace == .gamma {
                    saved = uuid.flatMap {
                        store.savedLevel(uuid: $0, backend: backend, subZero: settings.subZero)
                    }
                }
                brightness = softwareStart(id, saved: saved)
            }

            // Restore-on-reconnect: DDC monitors reset themselves on
            // power-cycle. Only for newly-appeared (or just-removed) DDC
            // displays. Intentionally also fires on the first scan at launch:
            // that covers monitors power-cycled while Luma wasn't running.
            if backend == .ddc, !excluded, (ddcLevels[id] ?? nil) != nil,
               previous[id] == nil || removedIDs.contains(id),
               previous[id]?.writePending != true,
               let saved,
               abs(saved - brightness) > 0.01 {
                restore.append((id, saved, previous[id]?.writeGen))
            }

            let name = names[id] ?? (builtin ? "Built-in Display" : "Display \(id)")
            list.append(DisplayInfo(
                id: id, name: name, builtin: builtin, backend: backend,
                brightness: brightness, excluded: excluded, uuid: uuid
            ))
        }

        // Externals first (the ones people actually adjust), built-in last.
        list.sort { ($0.builtin ? 1 : 0, $0.id) < ($1.builtin ? 1 : 0, $1.id) }

        // Install atomically; writes that raced the rescan win over the
        // values the rescan read (their queued Set lands on hardware last).
        // Re-read exclusions here (not the pre-refresh snapshot): the rescan
        // spends seconds in DDC I/O, and a toggle during that window must not
        // be reverted by installing a list built from stale exclusion state.
        var retryBackendChanges = false
        var mappingChanged = false
        var changedBackends: Set<CGDirectDisplayID> = []
        withEffects {
            let liveSettings = store.settings.get()
            guard liveSettings.subZero == settings.subZero,
                  liveSettings.flickerFree == settings.flickerFree else {
                mappingChanged = true
                // Capability probes may have cleared an existing gamma factor;
                // put current state back before rerunning in the new mapping.
                for display in store.displays.get() where !display.excluded {
                    restoreGamma(id: display.id, backend: display.backend,
                                 logical: display.brightness)
                }
                return
            }
            let liveExcluded = liveSettings.excluded
            var deferredGammaRestore: [(CGDirectDisplayID, Backend, Float)] = []
            store.displays.withLock { current in
                for i in list.indices {
                    list[i].excluded = list[i].uuid.map { liveExcluded.contains($0) } ?? false
                    if let existing = current.first(where: { $0.id == list[i].id }) {
                        if existing.backend != list[i].backend {
                            let raced = previous[list[i].id]?.writePending == true
                                || genSnapshot[list[i].id] != existing.writeGen
                                || existing.writePending
                            if raced {
                                // Classification was based on a DDC read that
                                // began before this user write. Keep the old
                                // backend until a quiet rescan rather than
                                // letting a queued hardware write and new gamma
                                // fallback both affect the picture.
                                list[i].backend = existing.backend
                                list[i].brightness = existing.brightness
                                list[i].confirmedBrightness = existing.confirmedBrightness
                                list[i].writeGen = existing.writeGen
                                list[i].writePending = existing.writePending
                                list[i].writeFailed = existing.writeFailed
                                deferredGammaRestore.append(
                                    (existing.id, existing.backend, existing.brightness)
                                )
                                retryBackendChanges = true
                                continue
                            }
                            // Any queued callback belongs to the old backend.
                            // The freshly classified backend starts settled at
                            // the live/saved value chosen above.
                            list[i].writeGen = existing.writeGen &+ 1
                            changedBackends.insert(list[i].id)
                            continue
                        }
                        if previous[list[i].id]?.writePending == true
                            || genSnapshot[list[i].id] != existing.writeGen
                            || existing.writePending {
                            list[i].brightness = existing.brightness
                            list[i].confirmedBrightness = existing.confirmedBrightness
                            list[i].writePending = existing.writePending
                            list[i].writeFailed = existing.writeFailed
                        }
                        list[i].writeGen = existing.writeGen
                    }
                }
                current = list
            }
            // A capability probe may have written identity gamma before a
            // racing adjustment forced the transition to be deferred.
            for (id, backend, logical) in deferredGammaRestore {
                restoreGamma(id: id, backend: backend, logical: logical)
            }
            // A backend transition is the one time an old Luma-owned transfer
            // table can otherwise survive into a hardware or unsupported path.
            for id in changedBackends {
                let display = list.first { $0.id == id }
                if let display, !display.excluded, display.backend != .none {
                    GammaDimmer.clear(id)     // drop the old dim, keep the warmth tint
                } else {
                    GammaDimmer.release(id)   // excluded or unmanaged: no dim, no tint
                }
            }
            // Gamma tables reset on reconfigure/wake — re-assert any dim factors.
            reassertGamma()
            // Flicker-free: raise the backlight only now, with the software
            // dim already painted and the classification installed.
            for d in list where pinIntent.contains(d.id) && d.backend == .gamma && !d.excluded {
                AppleBrightness.set(d.id, 1)
            }
            // A reconnected display gets a fresh pipe with dithering back on.
            if liveSettings.reduceDither { Dither.set(enabled: false) }
            for item in restore {
                // A key, slider, profile, or URL command that arrived during
                // the slow DDC read owns the newer generation. Reconnect
                // healing must never overwrite that explicit user intent.
                let generation = store.displays.get()
                    .first(where: { $0.id == item.id })?.writeGen
                // A backend change in this same install bumped the generation.
                let expected = (item.generation ?? 0) &+ (changedBackends.contains(item.id) ? 1 : 0)
                guard generation == expected else { continue }
                apply(id: item.id, value: item.level)
            }
        }
        if mappingChanged {
            scheduleRescan()
            return
        }
        if retryBackendChanges {
            rescanQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.scheduleRescan()
            }
        }
        // Display topology can settle before DisplayServices is ready, and a
        // DDC bus can stay dead for a while after wake. Look again without
        // requiring the user to open the panel: one follow-up per scan,
        // carrying both countdowns, so retries never fan out. Five DDC looks
        // 4 s apart is about 20 s past the wake delay.
        let appleNeedsRetry = appleRetries > 0 && list.contains(where: {
            !$0.excluded && $0.backend != .apple
                && DisplayManager.vendor($0.id) == DisplayManager.appleVendorID
                && !($0.builtin && settings.flickerFree)
        })
        if retryDDCRead || appleNeedsRetry {
            rescanQueue.asyncAfter(deadline: .now() + (appleNeedsRetry ? 2 : 4)) { [weak self] in
                self?.rescanDisplays(removedIDs: removedIDs.union(retryIDs),
                                     appleRetries: appleNeedsRetry ? appleRetries - 1 : appleRetries,
                                     ddcRetries: retryDDCRead ? ddcRetries - 1 : ddcRetries)
            }
        }
        store.notifyChanged()
    }

    private func refreshAppleBackend(id: CGDirectDisplayID) {
        let settings = store.settings.get()
        let subZero = settings.subZero
        guard let snapshot = store.displays.get().first(where: { $0.id == id }),
              !(snapshot.builtin && settings.flickerFree),
              !snapshot.excluded, !snapshot.writePending,
              snapshot.backend == .gamma || snapshot.backend == .none else { return }
        // Hardware and WindowServer calls happen here, outside the display
        // lock: the event-tap callback reads that lock on every brightness
        // key, and must never wait behind an IPC round-trip.
        let hardware = AppleBrightness.supportedReading(id)
        guard hardware != nil else { return }
        let cleared = snapshot.backend != .gamma || GammaDimmer.clear(id)
        store.displays.withLock { list in
            guard let i = list.firstIndex(where: { $0.id == id }),
                  list[i].writeGen == snapshot.writeGen else { return }
            Self.recoverAppleBackend(&list[i], subZero: subZero,
                                     read: { _ in hardware }, clearGamma: { _ in cleared })
        }
    }

    /// Shared by absolute writes and relative steps. Hardware reads and gamma
    /// cleanup are injectable so reconnect recovery can be checked without a panel.
    static func recoverAppleBackend(
        _ display: inout DisplayInfo, subZero: Bool,
        read: (CGDirectDisplayID) -> Float? = AppleBrightness.supportedReading,
        clearGamma: (CGDirectDisplayID) -> Bool = GammaDimmer.clear
    ) {
        guard !display.excluded, !display.writePending,
              display.backend == .gamma || display.backend == .none,
              let hardware = read(display.id), hardware.isFinite,
              (0...1).contains(hardware) else { return }
        // Do not install a hardware backend while its old software dim survives.
        guard display.backend != .gamma || clearGamma(display.id) else { return }
        display.backend = .apple
        display.brightness = logicalLevel(backlight: hardware, subZero: subZero)
        display.confirmedBrightness = display.brightness
        display.writeGen &+= 1
        display.writeFailed = false
        Log.note("display \(display.id): recovered Apple backlight control")
    }

    /// True if `id` mirrors another display, i.e. something else renders it.
    private func mirrorSlave(_ id: CGDirectDisplayID) -> Bool {
        DisplayManager.mirrorsAnother(id)
    }

    /// `.gamma` only if this display actually accepts a transfer table.
    /// AirPlay, Sidecar and DisplayLink screens do not, and CoreGraphics says
    /// so rather than failing silently — so ask before offering a slider.
    /// The probe writes identity gamma; `reassertGamma()` restores the real
    /// factor at the end of the rescan.
    private func softwareBackend(_ id: CGDirectDisplayID, previous: Backend?) -> Backend {
        // Once a display has accepted a transfer table, avoid an identity write
        // just to rediscover that fact on every scan.
        if previous == .gamma { return .gamma }
        return withEffects { GammaDimmer.clear(id) ? .gamma : .none }
    }

    /// Re-assert the correct gamma for every display (no backlight writes),
    /// driven from the store — after wake/reconfigure zeroed the tables, or a
    /// backend changed.
    private func reassertGamma() {
        let subZero = store.settings.get().subZero
        for d in store.displays.get() where !d.excluded {
            switch d.backend {
            case .gamma:
                GammaDimmer.set(d.id, factor: GammaDimmer.floor + d.brightness * (1 - GammaDimmer.floor))
            case .apple, .ddc:
                let gamma = subZero ? Self.splitSubZero(d.brightness).gamma : 1
                if gamma < 1 { GammaDimmer.set(d.id, factor: gamma) }
                else { GammaDimmer.reassert(d.id) }
            case .none:
                break
            }
        }
    }

    /// Repaint Luma's gamma tables only: no DDC, no backlight. macOS resets
    /// them on wake, display wake, mode changes and when another app restores
    /// ColorSync, none of which is a topology change that triggers a rescan.
    func reassert() {
        withEffects { reassertGamma() }
    }

    /// Last thing before exit. Gamma tables restore themselves when the
    /// process ends, but a pinned backlight and a dithering switch do not.
    func prepareToQuit() {
        let settings = store.settings.get()
        withEffects {
            finishGlides()
            handBackPinnedBacklight()
            if settings.reduceDither { Dither.set(enabled: true) }
        }
    }

    /// Flicker-free keeps the built-in backlight at 100% and dims in gamma.
    /// Whenever that software dim goes away, the level goes back to the
    /// backlight so the panel does not jump to full brightness.
    private func handBackPinnedBacklight(only id: CGDirectDisplayID? = nil) {
        for d in store.displays.get() where d.builtin && d.backend == .gamma && !d.excluded {
            if let id, d.id != id { continue }
            AppleBrightness.set(d.id, max(d.brightness, Self.handBackFloor))
        }
    }

    /// One native key step. The software dim bottoms out at a visible floor;
    /// a backlight written to 0 is a panel switched off.
    static let handBackFloor: Float = 1.0 / 16

    // MARK: - Warmth and display health

    /// Tint every managed display. Excluded and unsupported displays are left
    /// alone; a display that refuses a table simply stays neutral.
    func setWarmth(level: Float) {
        setWarmth(tint: Warmth.rgb(level))
    }

    /// The colour itself, for a glide that moves through colour, not level.
    func setWarmth(tint: Warmth.RGB) {
        withEffects {
            let ids = store.displays.get()
                .filter { !$0.excluded && $0.backend != .none }
                .map(\.id)
            GammaDimmer.setTint(tint, on: ids)
        }
    }

    /// Flicker-free changes how the built-in display is classified; a rescan
    /// moves it between the backlight and the gamma table.
    func setFlickerFree(_ on: Bool) {
        var settings = store.settings.get()
        guard settings.flickerFree != on else { return }
        settings.flickerFree = on
        store.updateSettings(settings)
        if !on {
            withEffects {
                finishGlides()
                let pinned = store.displays.get().filter {
                    $0.builtin && $0.backend == .gamma && !$0.excluded
                }
                // Hand the level back to the backlight, then drop the software
                // dim and reclassify in the same critical section, so the two
                // never stack and the panel never jumps to the pinned 100%.
                handBackPinnedBacklight()
                for d in pinned { refreshAppleBackend(id: d.id) }
            }
        }
        scheduleRescan()
    }

    /// Auto-brightness or another app can move the pinned backlight; put it
    /// back so flicker-free stays flicker-free.
    func repinFlickerFree() {
        // Paused hands the brightness keys to macOS; don't fight them.
        guard store.settings.get().flickerFree, !store.paused.get() else { return }
        withEffects {
            for d in store.displays.get() where d.builtin && d.backend == .gamma && !d.excluded {
                if let level = AppleBrightness.get(d.id), level < 0.99 { AppleBrightness.set(d.id, 1) }
            }
        }
    }

    /// Re-read Apple backends (cheap) so the popover opens with live values.
    func refreshAppleLevels() {
        withEffects { refreshAppleLevelsSerialized() }
    }

    private func refreshAppleLevelsSerialized() {
        let subZero = store.settings.get().subZero
        // A display mid-glide reads somewhere on the way, and the store already
        // holds where it is going: skip it, as a pending write is skipped.
        // This also runs four times a second while the panel is open, so it
        // must not land glides.
        let snapshot = store.displays.get().filter {
            $0.backend == .apple && !$0.excluded && !$0.writePending && glides[$0.id] == nil
        }
        for display in snapshot {
            guard let hardware = AppleBrightness.get(display.id) else { continue }
            let logical = Self.logicalLevel(backlight: hardware,
                                            previous: display.brightness,
                                            subZero: subZero)
            if subZero, display.brightness < Self.subZeroTail,
               logical >= Self.subZeroTail {
                GammaDimmer.clear(display.id)
            }
            store.displays.withLock { list in
                guard let i = list.firstIndex(where: { $0.id == display.id }),
                      list[i].writeGen == display.writeGen, !list[i].writePending else { return }
                list[i].brightness = logical
                list[i].confirmedBrightness = logical
            }
        }
    }
}
