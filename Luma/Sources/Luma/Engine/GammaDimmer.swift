import CoreGraphics

/// Owns each display's gamma transfer table. Three jobs, one write:
///   • the sub-zero tail that lets any slider dim past the hardware backlight
///     floor (a too-bright panel at night),
///   • a fallback so DDC-less / mirrored displays are still controllable, and
///   • warmth: a per-channel tint all the way to hard red.
///
/// Every write is `base × factor × tint`, where `base` is the display's own
/// ColorSync table captured the first time Luma touches it, so a calibrated
/// display keeps its calibration under the dim and the tint.
///
/// Gamma is a shared per-display resource: anything else touching it (other
/// colour-temperature tools) will fight us, and macOS resets it on wake /
/// resolution change — so the BrightnessController re-asserts from the store
/// after wake/reconfigure. macOS also restores every table when the process
/// exits, so a crash can never leave a screen stuck dim or red.
enum GammaDimmer {
    /// Never fully black: a screen you can't get back from is a footgun.
    static let floor: Float = 0.12

    private struct Table { var r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue] }
    private struct State {
        var base: [CGDirectDisplayID: Table] = [:]
        var factor: [CGDirectDisplayID: Float] = [:]
        var tint = Warmth.RGB.neutral
    }
    private static let state = Locked(State())

    /// factor 1 = untouched, floor = darkest. False if the display refused it.
    @discardableResult
    static func set(_ id: CGDirectDisplayID, factor: Float) -> Bool {
        let f = min(1, max(floor, factor))
        state.withLock { $0.factor[id] = f }
        return write(id)
    }

    /// Drop Luma's dim on one display (sub-zero off, or backend regained);
    /// the warmth tint stays. Doubles as a harmless probe for whether gamma
    /// works here at all: AirPlay, Sidecar and DisplayLink screens accept no
    /// transfer table, and a slider driving a call that quietly errors is
    /// worse than one the UI admits it can't offer.
    @discardableResult
    static func clear(_ id: CGDirectDisplayID) -> Bool {
        state.withLock { $0.factor[id] = 1 }
        return write(id)
    }

    /// Hand a display back untouched — no dim, no tint (an excluded display).
    static func release(_ id: CGDirectDisplayID) {
        let base = state.withLock { s -> Table? in
            s.factor[id] = nil
            return s.base[id]
        }
        if let base { _ = put(id, base, 1, .neutral) }
    }

    /// Set the warmth tint and repaint `ids` with it.
    static func setTint(_ tint: Warmth.RGB, on ids: [CGDirectDisplayID]) {
        state.withLock { $0.tint = tint }
        for id in ids { write(id) }
    }

    /// Repaint a hardware-backed display the store says carries no dim, after
    /// macOS reset the table (wake, reconfigure). Drops any stale factor
    /// rather than trusting it, and writes only if Luma had something on the
    /// display, so untouched displays stay untouched.
    static func reassert(_ id: CGDirectDisplayID) {
        let busy = state.withLock { s -> Bool in
            let hadDim = (s.factor[id] ?? 1) < 1
            s.factor[id] = nil
            return hadDim || s.tint != .neutral
        }
        if busy { write(id) }
    }

    /// Forget displays that are gone. A returning display (or another one
    /// reusing the id) gets its base table read fresh and no inherited dim.
    static func forget(_ ids: Set<CGDirectDisplayID>) {
        guard !ids.isEmpty else { return }
        state.withLock { s in
            for id in ids { s.base[id] = nil; s.factor[id] = nil }
        }
    }

    @discardableResult
    private static func write(_ id: CGDirectDisplayID) -> Bool {
        guard let base = baseTable(id) else { return false }
        let (factor, tint) = state.withLock { ($0.factor[id] ?? 1, $0.tint) }
        return put(id, base, factor, tint)
    }

    private static func put(_ id: CGDirectDisplayID, _ t: Table, _ f: Float, _ tint: Warmth.RGB) -> Bool {
        let r = t.r.map { $0 * f * tint.r }
        let g = t.g.map { $0 * f * tint.g }
        let b = t.b.map { $0 * f * tint.b }
        return CGSetDisplayTransferByTable(id, UInt32(r.count), r, g, b) == .success
    }

    /// The ColorSync table as macOS left it, read once per display. Falls back
    /// to a linear ramp if the display won't report one.
    private static func baseTable(_ id: CGDirectDisplayID) -> Table? {
        if let known = state.withLock({ $0.base[id] }) { return known }
        let capacity = max(2, CGDisplayGammaTableCapacity(id))
        var r = [CGGammaValue](repeating: 0, count: Int(capacity)), g = r, b = r
        var count: UInt32 = 0
        let table: Table
        if CGGetDisplayTransferByTable(id, capacity, &r, &g, &b, &count) == .success, count >= 2 {
            let n = Int(count)
            table = Table(r: Array(r.prefix(n)), g: Array(g.prefix(n)), b: Array(b.prefix(n)))
        } else {
            let ramp = (0..<256).map { CGGammaValue($0) / 255 }
            table = Table(r: ramp, g: ramp, b: ramp)
        }
        state.withLock { $0.base[id] = table }
        return table
    }
}
