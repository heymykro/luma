import AppKit
import SwiftUI

/// The brightness pill: a non-activating borderless window shown on the
/// display under the pointer. It auto-hides unless hovered or dragged.
final class HUDController {
    fileprivate final class Model: ObservableObject {
        @Published var value: Float = 0.5
        @Published var position: HUDPosition = .top
        /// Showing warmth (the brightness keys with the warmth modifier) rather than brightness.
        @Published var warmth = false
    }
    private var lastValue: Float = -1
    /// Opens Settings at Dim below the minimum. Set by the app.
    var showDimSetting: (() -> Void)?
    /// Sets warmth from a drag on the pill while it shows warmth; returns the
    /// level set. Set by the app.
    var setWarmth: ((Float) -> Float)?

    /// The NSScreen backing a CGDirectDisplayID.
    private static func screen(for id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
    }

    fileprivate static let horizontalSize = NSSize(width: 304, height: 64)
    fileprivate static let verticalSize = NSSize(width: 58, height: 220)
    fileprivate static let glassMargin: CGFloat = 12
    fileprivate static let cornerRadius: CGFloat = 30

    private static func windowSize(for surface: NSSize) -> NSSize {
        NSSize(width: surface.width + glassMargin * 2,
               height: surface.height + glassMargin * 2)
    }

    static func draggedValue(from start: Float, translation: CGFloat, travel: CGFloat) -> Float {
        guard travel > 0 else { return start }
        return min(max(start + Float(translation / travel), 0), 1)
    }

    private let store: Store
    private let controller: BrightnessController
    private let model = Model()
    private let window: NSWindow
    private var pointerInside = false
    private var dragging = false
    private var floorWatch = FloorWatch()
    private var hint: FloorHint?

    init(store: Store, controller: BrightnessController) {
        self.store = store
        self.controller = controller
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.windowSize(for: Self.horizontalSize)),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = true
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: HUDView(
            model: model,
            onHover: { [weak self] in self?.setPointerInside($0) },
            onDragging: { [weak self] in self?.setDragging($0) },
            onDrag: { [weak self] in self?.setBrightnessFromHUD($0) }
        ))
        window.contentView = content
    }

    /// Show/refresh the pill on the display under the pointer. Main thread.
    func show(value: Float) {
        let position = store.settings.get().hudPosition
        // Pushing past either endpoint gives a trackpad cue.
        if value == lastValue, value <= 0.001 || value >= 0.999 {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        // Still pressing darker at the very bottom: offer to go further, once the
        // pill is in place (it anchors the hint).
        let wantsDarker = floorWatch.record(value: value, previous: lastValue,
                                            now: ProcessInfo.processInfo.systemUptime)
        hint?.keepAlive()
        defer { if wantsDarker { offerDimBelowMinimum(position: position) } }
        lastValue = value
        // A drag on the pill owns what it shows until the drag ends.
        guard !(dragging && model.warmth) else { return }
        model.warmth = false
        model.value = value
        place(at: position)
    }

    /// Show/refresh the pill with warmth, for the brightness keys pressed with
    /// the warmth modifier. Main thread.
    func showWarmth(level: Float) {
        let position = store.settings.get().hudPosition
        guard !(dragging && !model.warmth) else { return }
        model.warmth = true
        model.value = level
        place(at: position)
    }

    private func place(at position: HUDPosition) {
        model.position = position
        if let id = DisplayManager.displayUnderMouse() {
            let screen = Self.screen(for: id)
            let bounds = DisplayManager.bounds(id)
            let horizontal = position == .top || position == .topRight
            let surfaceSize = horizontal ? Self.horizontalSize : Self.verticalSize
            let size = Self.windowSize(for: surfaceSize)

            if horizontal, let screen {
                let safe = screen.visibleFrame
                // visibleFrame handles the menu bar; the explicit inset also
                // protects fullscreen windows where the menu bar may hide but
                // the camera housing (notch or island) still occupies the top of the panel.
                let safeTop = min(safe.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
                let x = position == .top
                    ? safe.midX - size.width / 2
                    : safe.maxX - size.width - 4
                let y = safeTop - size.height
                window.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height),
                                display: true)
                showWindow()
                return
            }

            // CG global coords are top-left origin; AppKit is bottom-left.
            let primaryHeight = DisplayManager.bounds(CGMainDisplayID()).height
            let cgOrigin: CGPoint
            switch position {
            case .top:
                cgOrigin = CGPoint(x: bounds.midX - size.width / 2, y: bounds.minY)
            case .topRight:
                cgOrigin = CGPoint(x: bounds.maxX - size.width - 4, y: bounds.minY)
            case .left:
                cgOrigin = CGPoint(x: bounds.minX, y: bounds.midY - size.height / 2)
            case .right:
                cgOrigin = CGPoint(x: bounds.maxX - size.width, y: bounds.midY - size.height / 2)
            }
            let appKitY = primaryHeight - (cgOrigin.y + size.height)
            window.setFrame(
                NSRect(x: cgOrigin.x, y: appKitY, width: size.width, height: size.height),
                display: true
            )
        }

        showWindow()
    }

    private func showWindow() {
        window.alphaValue = 1
        window.orderFrontRegardless()
        // Long enough to reach the HUD with the pointer; hover then holds it.
        scheduleHide(after: 2.0)
    }

    /// The hint under the pill, only while "Dim below the minimum" is off. It
    /// can come back 20 s after it last left, up to five times a launch.
    private func offerDimBelowMinimum(position: HUDPosition) {
        guard !store.settings.get().subZero, hint == nil, hintOffers < 5,
              Date().timeIntervalSince(lastHintClosed) > 20 else { return }
        hintOffers += 1
        let anchor = window.frame
        let hint = FloorHint { [weak self] in
            self?.showDimSetting?()
        } onClose: { [weak self] in
            self?.hint = nil
            self?.lastHintClosed = Date()
        }
        self.hint = hint
        // A beat after the press, not on it: it reads as a reply, not a pop-up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { hint.show(beside: anchor, position: position) }
    }
    private var hintOffers = 0
    private var lastHintClosed = Date.distantPast

    private func setPointerInside(_ inside: Bool) {
        pointerInside = inside
        if inside { keepVisible() }
        else if !dragging { scheduleHide(after: 0.65) }
    }

    private func setDragging(_ active: Bool) {
        dragging = active
        if active { keepVisible() }
        // As long as after a key press: a finger has no hover to hold the
        // HUD open with, so it needs the same time to be reached again.
        else if !pointerInside { scheduleHide(after: 2.0) }
    }

    private func setBrightnessFromHUD(_ target: Float) {
        if model.warmth {
            if let applied = setWarmth?(target) { model.value = applied }
            return
        }
        guard !store.paused.get() else { return }
        let delta = target - model.value
        guard abs(delta) > 0.0001,
              let applied = controller.adjust(delta: delta, invertRouting: false, glide: false) else { return }
        model.value = applied
        lastValue = applied
    }

    private func keepVisible() {
        _ = nextGeneration()
        window.alphaValue = 1
        window.orderFrontRegardless()
    }

    private func nextGeneration() -> UInt64 {
        store.hudGen.withLock { generation in
            generation += 1
            return generation
        }
    }

    private func scheduleHide(after delay: TimeInterval) {
        let generation = nextGeneration()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.store.hudGen.get() == generation,
                  !self.pointerInside, !self.dragging else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.25
                self.window.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self, self.store.hudGen.get() == generation,
                      !self.pointerInside, !self.dragging else { return }
                self.window.orderOut(nil)
            }
        }
    }
}

/// Interactive brightness HUD: sun, live gauge, and current value.
private struct HUDView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject fileprivate var model: HUDController.Model
    let onHover: (Bool) -> Void
    let onDragging: (Bool) -> Void
    let onDrag: (Float) -> Void
    @State private var dragStart: Float?
    @State private var lastDetent = -1
    @State private var lastSentAt: TimeInterval = 0
    @State private var pendingDragValue: Float?

    private var percent: Int { Int((model.value * 100).rounded()) }

    fileprivate init(model: HUDController.Model,
                     onHover: @escaping (Bool) -> Void,
                     onDragging: @escaping (Bool) -> Void,
                     onDrag: @escaping (Float) -> Void) {
        self.model = model
        self.onHover = onHover
        self.onDragging = onDragging
        self.onDrag = onDrag
    }

    private var horizontal: Bool { model.position == .top || model.position == .topRight }
    private var icon: String { model.warmth ? "sun.horizon.fill" : "sun.max.fill" }
    private var foreground: Color { .primary }

    var body: some View {
        Group {
            if horizontal {
                HStack(spacing: 12) {
                    sun(icon, size: 15)
                    gauge(vertical: false)
                    Text("\(percent)")
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(foreground)
                        .frame(width: 26, alignment: .trailing)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            } else {
                VStack(spacing: 11) {
                    Text("\(percent)")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(foreground)
                    gauge(vertical: true)
                    sun(icon, size: 15)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 15)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .hudSurface()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: model.value)
        .contentShape(RoundedRectangle(
            cornerRadius: HUDController.cornerRadius,
            style: .continuous
        ))
        .onHover { inside in
            onHover(inside)
            (inside ? (horizontal ? NSCursor.resizeLeftRight : .resizeUpDown) : .arrow).set()
        }
        .gesture(dragGesture)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(model.warmth ? "Warmth" : "Brightness")
        .accessibilityValue("\(percent) percent")
        .accessibilityHint(horizontal ? "Drag left or right to adjust" : "Drag up or down to adjust")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onDrag(min(1, model.value + 1.0 / 16))
            case .decrement: onDrag(max(0, model.value - 1.0 / 16))
            @unknown default: break
            }
        }
        .padding(HUDController.glassMargin)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { drag in
                if dragStart == nil {
                    dragStart = model.value
                    lastDetent = Int((model.value * 4).rounded())
                    onDragging(true)
                }
                guard let dragStart else { return }
                let translation = horizontal ? drag.translation.width : -drag.translation.height
                let travel = horizontal
                    ? HUDController.horizontalSize.width
                    : HUDController.verticalSize.height
                let value = HUDController.draggedValue(
                    from: dragStart, translation: translation, travel: travel
                )
                let detent = Int((value * 4).rounded())
                if detent != lastDetent {
                    lastDetent = detent
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
                pendingDragValue = value
                let now = ProcessInfo.processInfo.systemUptime
                guard now - lastSentAt >= 1.0 / 60.0 else { return }
                lastSentAt = now
                pendingDragValue = nil
                onDrag(value)
            }
            .onEnded { _ in
                if let pendingDragValue { onDrag(pendingDragValue) }
                dragStart = nil
                lastDetent = -1
                lastSentAt = 0
                pendingDragValue = nil
                onDragging(false)
            }
    }

    private func sun(_ name: String, size: CGFloat) -> some View {
        Image(systemName: name)
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(foreground)
    }

    /// Control Center's slider: a solid fill on a quiet track, thick enough to read at a glance.
    private func gauge(vertical: Bool) -> some View {
        HUDGauge(value: CGFloat(model.value), vertical: vertical)
            .frame(width: vertical ? 6 : nil, height: vertical ? nil : 6)
    }
}

/// The bar, solid as the system indicator's: white on its glass, which stays mid to dark grey over
/// anything; near-black in Light mode before macOS 26, on the light material.
private struct HUDGauge: View {
    let value: CGFloat
    let vertical: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink = scheme == .dark ? Color.white : Color.black.opacity(0.82)
        GeometryReader { geo in
            let full = vertical ? geo.size.height : geo.size.width
            let fill = max(6, full * value)
            ZStack(alignment: vertical ? .bottom : .leading) {
                Capsule().fill(ink.opacity(0.16))
                Capsule().fill(ink)
                    .frame(width: vertical ? nil : fill, height: vertical ? fill : nil)
            }
        }
    }
}

private extension View {
    /// The hint's glass: the pill's, on a slim capsule.
    func hintSurface() -> some View {
        modifier(SystemGlass(shape: RoundedRectangle(cornerRadius: 19, style: .continuous), cornerRadius: 19))
    }

    func hudSurface() -> some View {
        modifier(SystemGlass(shape: hudShape, cornerRadius: HUDController.cornerRadius))
    }

    private var hudShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: HUDController.cornerRadius, style: .continuous)
    }
}

/// The glass of macOS's own brightness indicator. That indicator uses a variant of the system glass
/// that apps are not offered. This is the same glass view set to that variant (11) and tuned against
/// the real indicator, side by side on an even backdrop with the same content crossing every edge:
/// - strong refraction at the edge, so what is behind the rim is pulled in from the middle and the
///   inside reads flat right up to the edge, as the system's does;
/// - a face lifted and eased (0.12 to 0.80): 51 grey behind reads 63 inside (system 64), white
///   behind reads 198 (system 198);
/// - one even hairline rim all the way round, instead of the two corner highlights whose arcs end in
///   a hard cut, and no dark band inside the edge.
/// The glass resets these when what is behind it changes, so they are reapplied while it is on
/// screen. Every private piece is checked first: without them this is plain system glass. Before
/// macOS 26, a material.
private struct SystemGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            // the tuned glass stays mid to dark grey over anything, in Light mode too: white on it
            content.environment(\.colorScheme, .dark).background(IndicatorGlass(cornerRadius: cornerRadius))
        } else {
            content
                .background(shape.fill(.ultraThinMaterial))
                .overlay(shape.stroke(Color.primary.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
        }
    }
}

@available(macOS 26.0, *)
private struct IndicatorGlass: NSViewRepresentable {
    let cornerRadius: CGFloat
    func makeNSView(context: Context) -> IndicatorGlassView { IndicatorGlassView(cornerRadius: cornerRadius) }
    func updateNSView(_ view: IndicatorGlassView, context: Context) { view.cornerRadius = cornerRadius }
}

@available(macOS 26.0, *)
final class IndicatorGlassView: NSGlassEffectView {
    /// The glass filter's settings, by name, as matched against the system indicator.
    private static let tuning: [String: Any] = [
        // blur heavy at the edge and light inside (the edge-distance ramp below): content under the rim
        // melts away, with no banding, while text further in still shows through
        "inputBlurRadius": 6,
        "inputBlurDistance1": 0,
        "inputBlurOpacity0": 0.15,
        "inputBlurOpacity1": 1,
        "inputFaceOpacity": 1,
        "inputFaceColorMatrixWhite": 0.80,
        "inputFaceColorMatrixBlack": 0.12,
        "inputFaceColorMatrixSaturation": 1.3,
        "inputFaceColorMatrixFillColor": CGColor(gray: 0, alpha: 0),
    ]
    /// The edge refraction and blur ramp, matched on the system's 64-point-tall shape and scaled with this one's short
    /// side: a fixed depth would reach past the middle of the slim hint and drag in what is at its ends.
    private var refraction: [String: Any] {
        let scale = max(0.3, min(bounds.width, bounds.height) / 64)
        return ["inputInnerRefractionHeight": 20 * scale, "inputInnerRefractionAmount": -80 * scale,
                "inputBlurDistance0": -8 * scale]
    }

    /// The rim: the key and fill highlights each spread right round (π), thin and soft, so together
    /// they make one even hairline with no ends. Light mode draws them a little dimmer, so they are a
    /// little stronger there (matched on both: the system looks the same in either mode).
    private var rim: [String: Double] {
        let amount = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.36 : 0.46
        return ["keyHeight": 1.1, "fillHeight": 1.1, "keySpread": .pi, "fillSpread": .pi, "keyAmount": amount, "fillAmount": amount]
    }
    private var timer: Timer?

    init(cornerRadius: CGFloat) {
        super.init(frame: .zero)
        self.cornerRadius = cornerRadius
        let setVariant = NSSelectorFromString("set_variant:")
        if responds(to: setVariant) {
            typealias SetInt = @convention(c) (AnyObject, Selector, Int) -> Void
            unsafeBitCast(method(for: setVariant), to: SetInt.self)(self, setVariant, 11)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // The glass puts its own settings back when what is behind it changes, so they are reapplied a
    // few times a second while it is on screen; hidden (ordered out or faded), a tick does nothing.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowShownOrHidden),
                                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        windowShownOrHidden()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        tune()
    }

    override func layout() {
        super.layout()
        tune()
        windowShownOrHidden()
    }

    /// On screen, even while fading in from transparent (the hint does): tuned from its first frame.
    private var showing: Bool { window?.isVisible ?? false }

    /// The tick runs only while the glass is on screen, and stops itself once it is hidden.
    @objc private func windowShownOrHidden() {
        guard showing else { timer?.invalidate(); timer = nil; return }
        guard timer == nil else { return }
        tune()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] t in
            guard let self, self.showing else { t.invalidate(); self?.timer = nil; return }
            self.tune()
        }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tune() {
        guard let root = layer else { return }
        // The shape effects are replaced with edited copies: edited in place, they are not redrawn.
        for sdf in Self.layers(in: root, named: "CASDFLayer") where sdf.responds(to: NSSelectorFromString("setEffect:")) {
            guard let effect = sdf.value(forKey: "effect") as? NSObject else { continue }
            switch String(describing: type(of: effect)) {
            case "CASDFKeyFillHighlightEffect":
                let rim = self.rim
                guard rim.keys.allSatisfy({ effect.responds(to: NSSelectorFromString("set" + $0.prefix(1).uppercased() + $0.dropFirst() + ":")) }),
                      !rim.allSatisfy({ (effect.value(forKey: $0.key) as? Double) == $0.value }),
                      let copy = effect.copy() as? NSObject else { continue }
                for (key, value) in rim { copy.setValue(value, forKey: key) }
                sdf.setValue(copy, forKey: "effect")
            case "CASDFGradientEffect":
                // the dark band just inside the edge: made clear
                guard effect.responds(to: NSSelectorFromString("setColors:")),
                      let colors = effect.value(forKey: "colors") as? [CGColor], colors.contains(where: { $0.alpha > 0 }),
                      let copy = effect.copy() as? NSObject else { continue }
                copy.setValue(colors.map { $0.copy(alpha: 0) ?? $0 }, forKey: "colors")
                sdf.setValue(copy, forKey: "effect")
            default: continue
            }
        }
        for backdrop in Self.glassLayers(in: root) {
            guard let filter = (backdrop.filters as? [NSObject])?.first(where: Self.isGlass),
                  let keys = Self.inputKeys(of: filter) else { continue }
            for (key, value) in Self.tuning.merging(refraction, uniquingKeysWith: { $1 }) where keys.contains(key) {
                let path = "filters.glassBackground." + key
                if let number = value as? Double, (backdrop.value(forKeyPath: path) as? NSNumber)?.doubleValue == number { continue }
                backdrop.setValue(value, forKeyPath: path)
            }
        }
    }

    private static func isGlass(_ filter: NSObject) -> Bool {
        filter.responds(to: NSSelectorFromString("name")) && (filter.value(forKey: "name") as? String) == "glassBackground"
    }

    private static func inputKeys(of filter: NSObject) -> Set<String>? {
        let sel = NSSelectorFromString("inputKeys")
        guard filter.responds(to: sel), let keys = filter.perform(sel)?.takeUnretainedValue() as? [String] else { return nil }
        return Set(keys)
    }

    private static func layers(in layer: CALayer, named name: String) -> [CALayer] {
        var found: [CALayer] = String(describing: type(of: layer)) == name ? [layer] : []
        for sub in layer.sublayers ?? [] { found += layers(in: sub, named: name) }
        return found
    }

    private static func glassLayers(in layer: CALayer) -> [CALayer] {
        var found: [CALayer] = []
        if let filters = layer.filters as? [NSObject], filters.contains(where: isGlass) { found.append(layer) }
        for sub in layer.sublayers ?? [] { found += glassLayers(in: sub) }
        return found
    }

    deinit { timer?.invalidate() }
}

/// Spots a clear wish to go darker than a display allows: brightness already at
/// the bottom, and darker pressed three more times within three seconds.
struct FloorWatch {
    private var pushes: [TimeInterval] = []
    private var lastEvent: TimeInterval = -.infinity

    /// True once, when the wish is clear; it starts counting again after. Only distinct presses count:
    /// a held key's auto-repeat and a scroll arrive less than 0.15 s apart and run together as one.
    mutating func record(value: Float, previous: Float, now: TimeInterval) -> Bool {
        defer { lastEvent = now }
        guard value <= 0.001 else { pushes.removeAll(); return false }
        guard previous <= 0.001 else { return false }      // this press only reached the bottom
        guard now - lastEvent >= 0.15 else { return false } // still the same press (repeat or scroll)
        pushes = pushes.filter { now - $0 < 3 } + [now]
        guard pushes.count >= 3 else { return false }
        pushes.removeAll()
        return true
    }
}

/// "Want it darker?" with a button that turns on Dim below the minimum. A small
/// glass strip beside the brightness pill; it takes clicks without taking focus.
/// It springs out of the pill, and leaves with it: a few seconds after the last
/// press, unless the pointer is on it.
private final class FloorHint {
    private let panel: NSPanel
    private let state = FloorHintView.Shared()
    private let onClose: () -> Void
    private var closing: DispatchWorkItem?
    private static let linger: TimeInterval = 3.5

    init(open: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.onClose = onClose
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let state = self.state
        let host = NSHostingView(rootView: FloorHintView(state: state) { [weak self] in
            open()
            self?.close(after: 0)
        })
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        state.onHover = { [weak self] inside in if !inside { self?.close(after: 1.2) } }
    }

    /// Beside the pill's window: under it for the top positions, inward from an edge.
    func show(beside hud: NSRect, position: HUDPosition) {
        let size = panel.frame.size
        var origin: NSPoint
        switch position {
        case .top, .topRight:
            let gap: CGFloat = 6, margins = HUDController.glassMargin * 2
            origin = NSPoint(x: hud.midX - size.width / 2, y: hud.minY - size.height + margins - gap)
        case .left: origin = NSPoint(x: hud.maxX - 8, y: hud.midY - size.height / 2)
        case .right: origin = NSPoint(x: hud.minX - size.width + 8, y: hud.midY - size.height / 2)
        }
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(hud) }) {
            let v = screen.visibleFrame
            origin.x = min(max(origin.x, v.minX + 4), v.maxX - size.width - 4)
        }
        state.from = position
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.22; panel.animator().alphaValue = 1 }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { state.shown = true }
        close(after: Self.linger)
    }

    /// Another press: stay as long as the pill does.
    func keepAlive() {
        guard state.shown else { return }
        close(after: Self.linger)
    }

    private func close(after delay: TimeInterval) {
        closing?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if delay > 0, self.state.hovered { return }   // leaving it closes it
            withAnimation(.easeIn(duration: 0.22)) { self.state.shown = false }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.22; self.panel.animator().alphaValue = 0 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                self.panel.orderOut(nil)
                self.onClose()
            }
        }
        closing = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

private struct FloorHintView: View {
    final class Shared: ObservableObject {
        @Published var shown = false
        var hovered = false
        var from = HUDPosition.top
        var onHover: ((Bool) -> Void)?
    }
    @ObservedObject var state: Shared
    let open: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// It comes out of the pill: down from a top pill, inward from an edge one.
    private var away: CGSize {
        guard !reduceMotion else { return .zero }
        switch state.from {
        case .top, .topRight: return CGSize(width: 0, height: -10)
        case .left: return CGSize(width: -10, height: 0)
        case .right: return CGSize(width: 10, height: 0)
        }
    }

    @State private var hover = false

    var body: some View {
        // One slim line, as wide as the brightness pill above it. The whole strip
        // is the button; it lifts a little under the pointer.
        Button(action: open) {
            HStack(spacing: 8) {
                // white like everything else on the glass (as the system's icons are): orange vanished
                // over anything orange behind it and was faint on the light grey; the chip is the accent
                Image(systemName: "moon.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Text("Want it darker?")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                // a solid chip, dark on Luma orange: it reads on light glass, dark glass and in red alone
                Text("Show me")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(red: 0.09, green: 0.05, blue: 0.01))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(Color(red: 1, green: 0.616, blue: 0.122).opacity(hover ? 1 : 0.92)))
            }
            .padding(.horizontal, 14)
            .frame(width: HUDController.horizontalSize.width, height: 38)
            .background(RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(Color.white.opacity(hover ? 0.06 : 0)))
            .contentShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
        }
        .buttonStyle(.plain)
        .hintSurface()
        .scaleEffect((state.shown || reduceMotion ? 1 : 0.95) * (hover && !reduceMotion ? 1.015 : 1))
        .offset(state.shown ? .zero : away)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hover)
        .padding(HUDController.glassMargin)
        .onHover { inside in
            hover = inside
            state.hovered = inside
            (inside ? NSCursor.pointingHand : NSCursor.arrow).set()
            state.onHover?(inside)
        }
        .accessibilityLabel("Want it darker? Show Dim below the minimum in Settings")
    }
}
