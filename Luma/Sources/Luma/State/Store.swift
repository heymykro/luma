import CoreGraphics
import Foundation
import os

/// A value guarded by an unfair lock. The event-tap callback runs on its own
/// thread and reads flags on every keystroke; this keeps those reads cheap
/// without pulling in a dependency for atomics.
final class Locked<Value>: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Value>

    init(_ value: Value) { lock = OSAllocatedUnfairLock(uncheckedState: value) }

    func get() -> Value { lock.withLockUnchecked { $0 } }

    func set(_ newValue: Value) { lock.withLockUnchecked { $0 = newValue } }

    @discardableResult
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLockUnchecked(body) }
}

/// Thread-safe canonical state. UI observes via `onChange` (delivered on the
/// main queue); engine threads mutate directly.
final class Store: @unchecked Sendable {
    let displays = Locked<[DisplayInfo]>([])
    let settings: Locked<Settings>

    // Read on every event-tap callback — kept in separate cells so the tap
    // never contends with a display rescan.
    let paused = Locked(false)
    let overTray = Locked(false)
    /// Height of the menu-bar strip, taken from the status item's own window
    /// whenever the pointer enters it. A notch or camera island makes the
    /// strip taller than the classic 28 pt, by an amount no API states.
    let menuBarStrip = Locked<CGFloat>(28)
    let legacyFKeys: Locked<Bool>
    let flipMask: Locked<UInt64>

    /// Last user-set brightness per display UUID plus its coordinate space;
    /// restored when a DDC display reconnects (they reset on power-cycle).
    private struct SavedLevelsState {
        var entries: [String: SavedLevel]
        var revision: UInt64 = 0
        var dirty = false
    }
    private let savedLevels: Locked<SavedLevelsState>
    private let saveQueue = DispatchQueue(label: "luma.levels-save")
    private let pendingSave = Locked<DispatchWorkItem?>(nil)

    /// HUD auto-hide generation (a new keypress cancels the pending hide).
    let hudGen = Locked<UInt64>(0)

    /// Fired on the main queue after displays or settings change.
    var onChange: (() -> Void)?

    init() {
        let loaded = ConfigFiles.load(Settings.self, from: ConfigFiles.settings) ?? Settings()
        settings = Locked(loaded)
        legacyFKeys = Locked(loaded.legacyFKeys)
        flipMask = Locked(loaded.flipModifier.mask)
        var entries = ConfigFiles.loadSavedLevels() ?? [:]
        var migrated = false
        let legacySpace: SavedLevelSpace = loaded.subZero ? .subZero : .hardware
        for uuid in entries.keys where entries[uuid]?.space == nil {
            entries[uuid]?.space = legacySpace
            migrated = true
        }
        savedLevels = Locked(SavedLevelsState(entries: entries))
        // Finish the one-time legacy migration before the UI can toggle the
        // mapping. A gamma-only entry keeps the same number and retags itself
        // when its backend becomes known during the first display scan.
        if migrated, !ConfigFiles.saveSavedLevels(entries) {
            savedLevels.withLock { $0.dirty = true }
            scheduleLevelsSave()
        }
    }

    func notifyChanged() {
        DispatchQueue.main.async { self.onChange?() }
    }

    // MARK: - Settings

    /// Single path for settings changes (popover + tray): persists, mirrors
    /// the tap-thread flags, and syncs exclusion marks into the display list.
    func updateSettings(_ new: Settings) {
        legacyFKeys.set(new.legacyFKeys)
        flipMask.set(new.flipModifier.mask)
        settings.set(new)
        ConfigFiles.save(new, to: ConfigFiles.settings)
        displays.withLock { list in
            for i in list.indices {
                list[i].excluded = list[i].uuid.map { new.excluded.contains($0) } ?? false
            }
        }
        notifyChanged()
    }

    // MARK: - Saved levels

    func rememberLevel(uuid: String, value: Float, backend: Backend) {
        let space: SavedLevelSpace
        switch backend {
        case .apple, .ddc:
            space = settings.get().subZero ? .subZero : .hardware
        case .gamma, .none:
            space = .gamma
        }
        savedLevels.withLock { state in
            state.entries[uuid] = SavedLevel(value: value, space: space)
            state.revision &+= 1
            state.dirty = true
        }
        scheduleLevelsSave()
    }

    /// Return a saved value in the coordinate space expected by the display's
    /// current backend. Per-entry metadata makes interrupted sub-zero toggles
    /// and hardware↔software backend changes self-healing on the next scan.
    func savedLevel(uuid: String, backend: Backend, subZero enabled: Bool) -> Float? {
        let resolved = savedLevels.withLock { state -> (Float?, Bool) in
            guard var entry = state.entries[uuid] else { return (nil, false) }
            let original = entry
            let value = entry.resolve(for: backend, subZero: enabled)
            let changed = entry != original
            if changed {
                state.entries[uuid] = entry
                state.revision &+= 1
                state.dirty = true
            }
            return (value, changed)
        }
        if resolved.1 { scheduleLevelsSave() }
        return resolved.0
    }

    @discardableResult
    func reloadLevelsFromDisk() -> Bool {
        let legacySpace: SavedLevelSpace = settings.get().subZero ? .subZero : .hardware
        let result: (changed: Bool, needsSave: Bool) = saveQueue.sync {
            guard var disk = ConfigFiles.loadSavedLevels() else { return (false, false) }
            var needsSave = false
            for uuid in disk.keys where disk[uuid]?.space == nil {
                disk[uuid]?.space = legacySpace
                needsSave = true
            }
            return savedLevels.withLock { state in
                // A directory notification for settings.json must not overwrite
                // a newer, debounced value with the older levels file. Dirty and
                // entries share this lock, closing the previous check/set race.
                guard !state.dirty else { return (false, false) }
                let changed = disk != state.entries
                if changed {
                    state.entries = disk
                    state.revision &+= 1
                }
                if needsSave { state.dirty = true }
                return (changed, needsSave)
            }
        }
        if result.needsSave { scheduleLevelsSave() }
        return result.changed
    }

    private func scheduleLevelsSave() {
        // Debounced write: coalesce a burst of slider/key changes into one
        // save ~3s after the last one, off the main thread. No polling timer.
        let work = DispatchWorkItem { [weak self] in self?.flushLevelsOnSaveQueue() }
        pendingSave.withLock { pending in
            pending?.cancel()
            pending = work
        }
        saveQueue.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Mapping changes are rare and must be durable immediately. Each updated
    /// value and its coordinate-space marker share one atomic levels.json
    /// write; if the separate settings write is interrupted, the marker lets
    /// the next display scan convert the value back to the active mapping.
    func rememberLevelsImmediately(_ updates: [String: SavedLevel]) {
        guard !updates.isEmpty else { return }
        savedLevels.withLock { state in
            for (uuid, value) in updates { state.entries[uuid] = value }
            state.revision &+= 1
            state.dirty = true
        }
        pendingSave.withLock { pending in
            pending?.cancel()
            pending = nil
        }
        // Serialize behind any flush that already started; the transformed
        // snapshot must be the final writer.
        saveQueue.sync {
            let snapshot = savedLevels.get()
            let saved = ConfigFiles.saveSavedLevels(snapshot.entries)
            if saved {
                savedLevels.withLock { state in
                    if state.revision == snapshot.revision { state.dirty = false }
                }
            }
        }
    }

    /// Flush saved levels to disk if dirty (debounced saver + quit path).
    func flushLevels() {
        saveQueue.sync { flushLevelsOnSaveQueue() }
    }

    /// Every levels.json writer executes on saveQueue. In particular, an app-
    /// quit flush cannot overtake an older delayed snapshot and then be
    /// overwritten by it after `dirty` has already been cleared.
    private func flushLevelsOnSaveQueue() {
        guard let snapshot = savedLevels.withLock({ state -> SavedLevelsState? in
            state.dirty ? state : nil
        }) else { return }
        guard ConfigFiles.saveSavedLevels(snapshot.entries) else { return }
        savedLevels.withLock { state in
            if state.revision == snapshot.revision { state.dirty = false }
        }
    }
}
