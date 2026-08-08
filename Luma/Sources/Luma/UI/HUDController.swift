import AppKit
import SwiftUI

/// The brightness pill: a non-activating borderless window shown on the
/// display under the pointer. It auto-hides unless hovered or dragged.
final class HUDController {
    fileprivate final class Model: ObservableObject {
        @Published var value: Float = 0.5
        @Published var position: HUDPosition = .top
        @Published var bump = 0 // incremented to trigger an edge overshoot
    }
    private var lastValue: Float = -1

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
        // Pushing past 0 or 100 (value clamped, unchanged) bumps the pill and
        // ticks the trackpad — the "you're at the end" cue.
        if value == lastValue, value <= 0.001 || value >= 0.999 {
            model.bump += 1
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
        lastValue = value
        model.value = value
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
                // the physical notch still occupies the top of the panel.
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

    private func setPointerInside(_ inside: Bool) {
        pointerInside = inside
        if inside { keepVisible() }
        else if !dragging { scheduleHide(after: 0.65) }
    }

    private func setDragging(_ active: Bool) {
        dragging = active
        if active { keepVisible() }
        else if !pointerInside { scheduleHide(after: 0.65) }
    }

    private func setBrightnessFromHUD(_ target: Float) {
        guard !store.paused.get() else { return }
        let delta = target - model.value
        guard abs(delta) > 0.0001,
              let applied = controller.adjust(delta: delta, invertRouting: false) else { return }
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
                ctx.duration = 0.25
                self.window.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self, self.store.hudGen.get() == generation,
                      !self.pointerInside, !self.dragging else { return }
                self.window.orderOut(nil)
            }
        }
    }
}

/// Native-style Display HUD: title plus a min-to-max brightness gauge.
private struct HUDView: View {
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
    private var foreground: Color { .primary }

    var body: some View {
        Group {
            if horizontal {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("Display")
                            .font(.system(size: 14, weight: .bold))
                        Spacer()
                        Text("\(percent)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(foreground.opacity(0.85))
                    }
                    HStack(spacing: 6) {
                        sun("sun.min.fill", size: 14)
                        gauge(vertical: false)
                        sun("sun.max.fill", size: 18)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            } else {
                VStack(spacing: 12) {
                    sun("sun.max.fill", size: 18)
                    gauge(vertical: true)
                    sun("sun.min.fill", size: 14)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 17)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .hudSurface()
        .animation(.easeOut(duration: 0.15), value: model.value)
        // Edge overshoot: a springy squash-and-settle keyed on the bump count.
        .scaleEffect(model.bump % 2 == 0
            ? CGSize(width: 1, height: 1)
            : (horizontal ? CGSize(width: 0.96, height: 1) : CGSize(width: 1, height: 0.96)))
        .animation(.spring(response: 0.28, dampingFraction: 0.35), value: model.bump)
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
        .accessibilityLabel("Brightness")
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

    /// Solid white progress over the system's subdued white track.
    private func gauge(vertical: Bool) -> some View {
        GeometryReader { geo in
            let full = vertical ? geo.size.height : geo.size.width
            let fill = max(4, full * CGFloat(model.value))
            ZStack(alignment: vertical ? .bottom : .leading) {
                Capsule().fill(Color.white.opacity(0.26))
                Capsule().fill(Color.white)
                    .shadow(color: .black.opacity(0.18), radius: 0.5)
                    .frame(width: vertical ? nil : fill, height: vertical ? fill : nil)
            }
        }
        .frame(width: vertical ? 4 : nil, height: vertical ? nil : 4)
    }
}

private extension View {
    @ViewBuilder
    func hudSurface() -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular.interactive(), in: hudShape)
                .overlay(hudShape.stroke(Color.primary.opacity(0.3), lineWidth: 0.75))
        } else {
            background(hudShape.fill(.ultraThinMaterial))
                .overlay(hudShape
                    .stroke(Color.primary.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
        }
    }

    private var hudShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: HUDController.cornerRadius, style: .continuous)
    }
}
