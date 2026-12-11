import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Keyboard brightness-key interception via an active CGEventTap.
///
/// Brightness keys arrive by two routes, and we intercept both:
/// - plain keyDown keycodes: 144/145 (HID consumer usages on most third-party
///   keyboards) and opt-in 107/113 (legacy F14/F15);
/// - NX_SYSDEFINED (type 14, subtype 8) media-key events with
///   NX_KEYTYPE_BRIGHTNESS_UP(2)/DOWN(3): Apple keyboards, and some
///   third-party boards on macOS 26 (e.g. rotary-encoder knobs).
/// Consuming the NX route means built-in keyboard brightness keys follow
/// Luma's routing modes too. Requires the Accessibility permission.
final class KeyTap {
    private static let step: Float = 1.0 / 16.0
    private static let vkF14: Int64 = 107
    private static let vkF15: Int64 = 113
    // Verified live: 144 dims up, 145 dims down.
    private static let vkBrightnessUp: Int64 = 144
    private static let vkBrightnessDown: Int64 = 145

    private static let nxSysdefined: UInt32 = 14
    private static let nxSubtypeMediaKey: Int = 8
    private static let nxKeyBrightnessUp = 2
    private static let nxKeyBrightnessDown = 3
    private static let nxKeyDownState = 0x0A

    // Brightness change per scroll pixel. If your wheel feels inverted, the
    // sign convention of pointDeltaAxis1 differs on your device — flip here.
    private static let scrollGain: Float = 0.002

    private let store: Store
    private let controller: BrightnessController
    private let hud: HUDController
    // Two taps: an ACTIVE tap for the keys we consume, and a LISTEN-ONLY tap
    // for scroll so the WindowServer never blocks on Luma for system scrolls.
    private var keyPort: CFMachPort?
    private var scrollPort: CFMachPort?
    private var keySource: CFRunLoopSource?
    private var scrollSource: CFRunLoopSource?
    private let axWasTrusted = Locked(true)
    private var tapRunLoop: CFRunLoop?
    private let watchdogQueue = DispatchQueue(label: "luma.tap-watchdog", qos: .utility)
    private var watchdog: DispatchSourceTimer?
    /// Set when macOS switches a tap off; the watchdog re-arms it.
    private let osDisabledTap = Locked(false)
    /// Tap thread only: whether the last NX brightness key-down was consumed.
    /// Defaults to "passed through", and returns to it whenever Luma could
    /// have missed a key-down (paused, tap just installed), so a key-up is
    /// only ever swallowed when its own key-down was.
    private var nxDownConsumed = false
    /// The installed ports, readable from any thread so a revoke can kill
    /// them without waiting for the tap thread.
    private let livePorts = Locked<[CFMachPort]>([])
    private let breaker = Locked(TapBreaker())
    private static let slowCallbackNanos: UInt64 = 100_000_000 // 100 ms
    /// Called on the main queue when the breaker trips and keys are paused.
    var onTripped: (() -> Void)?
    /// Called on the main queue when Accessibility trust flips.
    var onAXChanged: ((Bool) -> Void)?
    /// Called on the main queue with a warmth step, when a brightness key is
    /// pressed with the warmth modifier held.
    var onWarmthStep: ((Float) -> Void)?
    /// Tap thread only: whether the held NX brightness key is changing warmth,
    /// decided on its key-down so its repeats do the same.
    private var nxWarmth = false

    // Steps accumulate here and drain on a serial queue, so bursts (fast
    // scrolls arrive per-pixel) coalesce into one net adjustment per pass.
    private let pendingDelta = Locked<(delta: Float, invert: Bool)>((0, false))
    private let adjustQueue = DispatchQueue(label: "luma.key-steps")

    init(store: Store, controller: BrightnessController, hud: HUDController) {
        self.store = store
        self.controller = controller
        self.hud = hud
    }

    /// Wait for Accessibility trust, then run the tap forever. The UI owns the
    /// prompt so the user sees an explanation before macOS asks.
    func start() {
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "key-tap"
        thread.qualityOfService = .userInteractive // a delayed callback risks the OS killing the tap
        thread.start()
    }

    private func run() {
        let runLoop = CFRunLoopGetCurrent()
        tapRunLoop = runLoop
        // Keeps the run loop alive while no tap is installed (before the
        // grant, after a revoke): a run loop with no sources returns.
        let keepAlive = CFRunLoopTimerCreateWithHandler(
            nil, CFAbsoluteTimeGetCurrent() + 1e10, 1e10, 0, 0) { _ in }
        CFRunLoopAddTimer(runLoop, keepAlive, .commonModes)

        let trusted = Accessibility.trusted
        axWasTrusted.set(trusted)
        DispatchQueue.main.async { self.onAXChanged?(trusted) }
        if trusted, createTaps() { Log.note("brightness key tap active") }

        // Revoking Accessibility while an active tap is installed freezes ALL
        // keyboard and mouse input system-wide: WindowServer keeps routing
        // events to a tap the process may no longer serve. The tap has to be
        // gone the moment trust goes, not on a slow poll. macOS posts this
        // notification whenever any app's Accessibility grant changes; trust
        // can lag it slightly, so re-check over the next second and a half.
        DispatchQueue.main.async {
            DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.apple.accessibility.api"),
                object: nil, queue: .main
            ) { [weak self] _ in
                for delay in [0.0, 0.25, 0.75, 1.5] {
                    self?.watchdogQueue.asyncAfter(deadline: .now() + delay) { self?.check() }
                }
            }
        }

        // Backstop for the notification, on its own low-priority queue so the
        // thread that every keystroke waits on does nothing but serve the tap.
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.check() }
        timer.resume()
        watchdog = timer

        CFRunLoopRun()
    }

    /// Watchdog pass, on `watchdogQueue`. Removing the taps is safe from here;
    /// anything that touches the tap thread's ports is handed to that thread,
    /// and only when there is something to do.
    private func check() {
        let trusted = Accessibility.trusted
        if !trusted { killTaps(reason: "accessibility revoked") }
        if axWasTrusted.withLock({ was -> Bool in defer { was = trusted }; return was != trusted }) {
            DispatchQueue.main.async { self.onAXChanged?(trusted) }
        }
        // Resuming keyboard control (panel, menu or luma://pause) is how the
        // user says "try again" after a trip.
        breaker.withLock { if $0.tripped, !store.paused.get() { $0 = TapBreaker() } }
        guard trusted, !breaker.withLock({ $0.tripped }) else { return }
        let missing = livePorts.get().count < 2
        // A tap macOS switched off for user input stays off for as long as
        // any app holds Secure Input; this pass re-arms it once that ends.
        let rearm = osDisabledTap.get() && !IsSecureEventInputEnabled()
        if missing || rearm { onTapThread { $0.maintain() } }
    }

    /// Tap thread: drop dead ports, re-enable a tap macOS switched off, and
    /// re-create missing taps after a re-grant (re-enabling a port the OS
    /// invalidated on revoke does not resume delivery).
    private func maintain() {
        if let port = keyPort, !CFMachPortIsValid(port) { teardownTaps() }
        if let port = scrollPort, !CFMachPortIsValid(port) { teardownTaps() }
        guard Accessibility.trusted, !breaker.withLock({ $0.tripped }) else { return }
        if osDisabledTap.get(), !IsSecureEventInputEnabled() {
            osDisabledTap.set(false)
            enableTaps()
            Log.note("key tap re-armed after a user-input disable")
        }
        if Self.needsTapRecreation(trusted: true, hasKeyTap: keyPort != nil,
                                   hasScrollTap: scrollPort != nil), createTaps() {
            Log.note("brightness key tap active")
        }
    }

    /// The key tap is always on; the scroll tap only while the pointer is
    /// over the menu-bar icon, so Luma is not woken for every scroll event
    /// in every app.
    private func enableTaps() {
        if let port = keyPort, CFMachPortIsValid(port) {
            CGEvent.tapEnable(tap: port, enable: true)
        }
        if let port = scrollPort, CFMachPortIsValid(port) {
            CGEvent.tapEnable(tap: port, enable: store.overTray.get())
        }
    }

    private func onTapThread(_ body: @escaping (KeyTap) -> Void) {
        guard let runLoop = tapRunLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            if let self { body(self) }
        }
        CFRunLoopWakeUp(runLoop)
    }

    /// Called when the pointer enters or leaves the menu-bar icon.
    func setScrollTapEnabled(_ on: Bool) {
        onTapThread { tap in
            guard let port = tap.scrollPort, CFMachPortIsValid(port) else { return }
            let allowed = Accessibility.trusted && !tap.breaker.withLock({ $0.tripped })
            CGEvent.tapEnable(tap: port, enable: on && allowed)
        }
    }

    static func needsTapRecreation(trusted: Bool, hasKeyTap: Bool, hasScrollTap: Bool) -> Bool {
        trusted && (!hasKeyTap || !hasScrollTap)
    }

    /// Remove the taps from any thread, immediately. Disabling stops delivery
    /// and invalidating the port detaches it from WindowServer for good; the
    /// tap thread drops its references the next time it has work.
    private func killTaps(reason: String) {
        let ports = livePorts.withLock { p -> [CFMachPort] in defer { p = [] }; return p }
        guard !ports.isEmpty else { return }
        for port in ports {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        Log.note("key tap removed: \(reason)")
    }

    /// (Re)create both taps on the current run loop. Returns false only if the
    /// active key tap couldn't be made (trust not yet propagated).
    private func createTaps() -> Bool {
        teardownTaps()
        nxDownConsumed = false
        // Never install an active tap without trust: that is the state that
        // freezes input, so don't create it even for a moment.
        guard Accessibility.trusted else { return false }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            Unmanaged<KeyTap>.fromOpaque(refcon!).takeUnretainedValue().handle(type: type, event: event)
        }
        let rl = CFRunLoopGetCurrent()

        let keyMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) | (1 << CGEventMask(Self.nxSysdefined))
        guard let kp = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: keyMask, callback: cb, userInfo: refcon
        ) else { return false }
        keyPort = kp
        keySource = CFMachPortCreateRunLoopSource(nil, kp, 0)
        CFRunLoopAddSource(rl, keySource, .commonModes)

        let scrollMask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue
        if let sp = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .listenOnly, eventsOfInterest: scrollMask, callback: cb, userInfo: refcon
        ) {
            scrollPort = sp
            scrollSource = CFMachPortCreateRunLoopSource(nil, sp, 0)
            CFRunLoopAddSource(rl, scrollSource, .commonModes)
            CGEvent.tapEnable(tap: sp, enable: store.overTray.get())
        }
        livePorts.set([keyPort, scrollPort].compactMap { $0 })
        return true
    }

    private func teardownTaps() {
        livePorts.set([])
        let rl = CFRunLoopGetCurrent()
        for src in [keySource, scrollSource] where src != nil {
            CFRunLoopRemoveSource(rl, src, .commonModes)
        }
        for port in [keyPort, scrollPort] where port != nil {
            CGEvent.tapEnable(tap: port!, enable: false)
            CFMachPortInvalidate(port!)
        }
        keyPort = nil; scrollPort = nil; keySource = nil; scrollSource = nil
    }

    /// macOS disabled a tap: it was too slow (timeout), or the user asked
    /// for taps to be disabled. Re-enabling unconditionally would defeat the
    /// OS's own protection and turn one stall into a repeating system-wide
    /// freeze, so re-enable only with trust and only while the breaker allows
    /// it. Tripping it removes the taps and pauses keyboard control until the
    /// user resumes.
    private func tapWasDisabled(byTimeout: Bool) {
        guard Accessibility.trusted else { killTaps(reason: "disabled without trust"); return }
        // A user-input disable is never re-armed from inside the callback.
        // The watchdog does it, only once no app holds Secure Input, and
        // after repeating the trust and breaker checks.
        guard byTimeout else {
            osDisabledTap.set(true)
            Log.note("key tap disabled by macOS for user input; waiting to re-arm")
            return
        }
        if strike() {
            enableTaps()
        } else {
            trip(reason: "macOS disabled the key tap repeatedly")
        }
    }

    /// Records a strike. On a trip it pauses under the same lock, so the
    /// watchdog can never see "tripped" with "paused" still false and take
    /// that for the user having resumed.
    private func strike() -> Bool {
        breaker.withLock { b in
            let ok = b.strike(at: Date())
            if !ok { store.paused.set(true) }
            return ok
        }
    }

    private func trip(reason: String) {
        killTaps(reason: reason)
        store.paused.set(true)
        store.notifyChanged()
        DispatchQueue.main.async { self.onTripped?() }
    }

    // MARK: - Tap callback (runs on the tap thread, every matched event)

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapWasDisabled(byTimeout: type == .tapDisabledByTimeout)
            return Unmanaged.passUnretained(event)
        }
        // Every keystroke and click waits on this callback. A slow one counts
        // against the same breaker as an OS timeout, before the OS has to act.
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            // The scroll tap is listen-only: it cannot hold input up.
            if type != .scrollWheel,
               DispatchTime.now().uptimeNanoseconds - started > Self.slowCallbackNanos,
               !strike() {
                trip(reason: "key tap callback stalled")
            }
        }
        if store.paused.get() {
            nxDownConsumed = false
            return Unmanaged.passUnretained(event) // paused: pass through untouched
        }

        if type == .keyDown {
            let keycode = event.getIntegerValueField(.keyboardEventKeycode)
            let legacy = store.legacyFKeys.get()
            let direction: Bool?
            switch keycode {
            case Self.vkBrightnessUp: direction = true
            case Self.vkBrightnessDown: direction = false
            case Self.vkF15 where legacy: direction = true
            case Self.vkF14 where legacy: direction = false
            default: direction = nil
            }
            if let up = direction {
                if warmthHeld(event) { warm(up: up, quarter: quarterStep(event)); return nil }
                return step(up: up, event: event, quarter: quarterStep(event))
            }
        }

        // NX_SYSDEFINED media keys (Apple keyboards, rotary knobs, ...).
        if type.rawValue == Self.nxSysdefined {
            if let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == Self.nxSubtypeMediaKey {
                let data1 = ns.data1
                let key = (data1 >> 16) & 0xFFFF
                if key == Self.nxKeyBrightnessUp || key == Self.nxKeyBrightnessDown {
                    // The key-up follows whatever the key-down did, so macOS
                    // never sees one half of a press without the other.
                    guard (data1 >> 8) & 0xFF == Self.nxKeyDownState else {
                        return nxDownConsumed ? nil : Unmanaged.passUnretained(event)
                    }
                    // A held key keeps the verdict of its first press. The
                    // route depends on where the pointer is, so deciding again
                    // on each auto-repeat could hand macOS repeats without
                    // their key-down, or a key-down without its key-up.
                    if data1 & 1 != 0 {
                        guard nxDownConsumed else { return Unmanaged.passUnretained(event) }
                        if nxWarmth {
                            warm(up: key == Self.nxKeyBrightnessUp, quarter: quarterStep(event))
                        } else {
                            _ = step(up: key == Self.nxKeyBrightnessUp, event: event,
                                     quarter: quarterStep(event))
                        }
                        return nil
                    }
                    nxWarmth = warmthHeld(event)
                    if nxWarmth {
                        nxDownConsumed = true
                        warm(up: key == Self.nxKeyBrightnessUp, quarter: quarterStep(event))
                        return nil
                    }
                    let result = step(up: key == Self.nxKeyBrightnessUp, event: event,
                                      quarter: quarterStep(event))
                    nxDownConsumed = result == nil
                    return result
                }
            }
        }

        // Scrolling over the tray icon adjusts brightness. Passed through
        // (the menu bar doesn't scroll anyway). MenuBarExtra's label hover
        // owns the flag, but menu tracking can swallow its exit event, so
        // verify the pointer is still in the menu-bar strip and self-heal.
        if type == .scrollWheel, store.overTray.get() {
            if !DisplayManager.pointInMenuBar(event.location, strip: store.menuBarStrip.get()) {
                store.overTray.set(false)
                if let port = scrollPort { CGEvent.tapEnable(tap: port, enable: false) }
                return Unmanaged.passUnretained(event)
            }
            let delta = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            if delta != 0 {
                enqueue(delta: Float(delta) * Self.scrollGain, invert: flipHeld(event))
            }
        }

        return Unmanaged.passUnretained(event)
    }

    private func flipHeld(_ event: CGEvent) -> Bool {
        event.flags.rawValue & store.flipMask.get() != 0
    }

    /// Whether the warmth modifier is held. Option+Shift stays the macOS
    /// fine brightness step even when the warmth key is one half of it, as it
    /// does for the flip modifier in `step`.
    private func warmthHeld(_ event: CGEvent) -> Bool {
        let mask = store.warmthMask.get()
        guard event.flags.rawValue & mask != 0 else { return false }
        let fineMask = CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskShift.rawValue
        return !(quarterStep(event) && mask & fineMask != 0)
    }

    /// A warmth step: up is more warmth, down is less, the way the slider
    /// and the indicator's bar fill. Warmth lives on the main thread, so the
    /// step goes there.
    private func warm(up: Bool, quarter: Bool) {
        let magnitude = quarter ? Self.step / 4 : Self.step
        let delta = up ? magnitude : -magnitude
        DispatchQueue.main.async { [weak self] in self?.onWarmthStep?(delta) }
    }

    /// macOS convention: Option+Shift moves brightness in 1/4 steps (finer).
    private func quarterStep(_ event: CGEvent) -> Bool {
        let flags = event.flags.rawValue
        return flags & CGEventFlags.maskAlternate.rawValue != 0
            && flags & CGEventFlags.maskShift.rawValue != 0
    }

    /// Route a brightness step. When there is nothing for Luma to adjust the
    /// key goes back to macOS if its native handling would land on the right
    /// display (so the built-in never feels dead), and is dropped otherwise:
    /// see `BrightnessController.keyRoute`.
    private func step(up: Bool, event: CGEvent, quarter: Bool) -> Unmanaged<CGEvent>? {
        // Option+Shift is the macOS fine-adjust chord. Suppress routing only
        // when the configured flip key is part of that chord; a separately held
        // Control or Command modifier still means what the user configured.
        let fineMask = CGEventFlags.maskAlternate.rawValue | CGEventFlags.maskShift.rawValue
        let suppressFlip = quarter && store.flipMask.get() & fineMask != 0
        let invert = suppressFlip ? false : flipHeld(event)
        switch controller.keyRoute(invertRouting: invert, at: event.location) {
        case .adjust: break
        case .passThrough: return Unmanaged.passUnretained(event)
        case .swallow: return nil
        }
        let magnitude = quarter ? Self.step / 4 : Self.step
        enqueue(delta: up ? magnitude : -magnitude, invert: invert)
        return nil
    }

    private func enqueue(delta: Float, invert: Bool) {
        let wasIdle = pendingDelta.withLock { pending -> Bool in
            let idle = pending.delta == 0
            pending.delta += delta
            pending.invert = invert
            return idle
        }
        guard wasIdle else { return } // a drain pass is already scheduled
        adjustQueue.async { [weak self] in
            guard let self else { return }
            let (delta, invert) = self.pendingDelta.withLock { pending -> (Float, Bool) in
                defer { pending = (0, false) }
                return pending
            }
            guard delta != 0 else { return }
            if let value = self.controller.adjust(delta: delta, invertRouting: invert) {
                DispatchQueue.main.async { self.hud.show(value: value) }
            }
        }
    }
}

/// Counts tap timeouts and stalls. Three within a minute and Luma stops
/// intercepting rather than keep holding up every keystroke and click.
struct TapBreaker {
    static let limit = 3
    static let window: TimeInterval = 60
    private(set) var strikes: [Date] = []
    private(set) var tripped = false

    /// Records a strike; returns false once the breaker has tripped.
    mutating func strike(at now: Date) -> Bool {
        strikes = strikes.filter { now.timeIntervalSince($0) < Self.window } + [now]
        if strikes.count >= Self.limit { tripped = true }
        return !tripped
    }
}
