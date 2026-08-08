import AppKit
import SwiftUI

/// The brightness pill: a click-through borderless window shown
/// on the display under the pointer whenever keys/knob/scroll change
/// brightness, auto-hidden after a beat.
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

    private static let horizontalSize = NSSize(width: 236, height: 46)
    private static let verticalSize = NSSize(width: 48, height: 200)

    private let store: Store
    private let model = Model()
    private let window: NSWindow

    init(store: Store) {
        self.store = store
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.horizontalSize),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: HUDView(model: model))
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.cornerRadius = 24
            glass.contentView = content
            window.contentView = glass
        } else {
            window.contentView = content
        }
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
            let size = horizontal ? Self.horizontalSize : Self.verticalSize

            if horizontal, let screen {
                let safe = screen.visibleFrame
                // visibleFrame handles the menu bar; the explicit inset also
                // protects fullscreen windows where the menu bar may hide but
                // the physical notch still occupies the top of the panel.
                let safeTop = min(safe.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
                let x = position == .top
                    ? safe.midX - size.width / 2
                    : safe.maxX - size.width - 16
                let y = safeTop - size.height - 12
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
                cgOrigin = CGPoint(x: bounds.midX - size.width / 2, y: bounds.minY + 12)
            case .topRight:
                cgOrigin = CGPoint(x: bounds.maxX - size.width - 16, y: bounds.minY + 12)
            case .left:
                cgOrigin = CGPoint(x: bounds.minX + 12, y: bounds.midY - size.height / 2)
            case .right:
                cgOrigin = CGPoint(x: bounds.maxX - size.width - 12, y: bounds.midY - size.height / 2)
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

        // Auto-hide, generation-guarded so a new keypress cancels the fade.
        let gen = store.hudGen.withLock { g -> UInt64 in
            g += 1
            return g
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.store.hudGen.get() == gen else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                self.window.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self, self.store.hudGen.get() == gen else { return }
                self.window.orderOut(nil)
            }
        }
    }
}

/// System-material pill: sun glyph, a slim fill gauge, and live percentage.
private struct HUDView: View {
    @ObservedObject fileprivate var model: HUDController.Model

    private var percent: Int { Int((model.value * 100).rounded()) }

    fileprivate init(model: HUDController.Model) {
        self.model = model
    }

    private var horizontal: Bool { model.position == .top || model.position == .topRight }
    private var foreground: Color { .primary }

    var body: some View {
        Group {
            if horizontal {
                HStack(spacing: 12) {
                    sun
                    gauge(vertical: false)
                    Text("\(percent)")
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(foreground.opacity(0.85))
                        .frame(width: 26, alignment: .trailing)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            } else {
                VStack(spacing: 11) {
                    Text("\(percent)")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(foreground.opacity(0.85))
                    gauge(vertical: true)
                    sun
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 15)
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
    }

    private var sun: some View {
        Image(systemName: "sun.max.fill")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(foreground)
    }

    /// A 7pt-thick rounded track using the current adaptive foreground; grows
    /// left→right or bottom→top. Minimum length keeps it visible near 0%.
    private func gauge(vertical: Bool) -> some View {
        GeometryReader { geo in
            let full = vertical ? geo.size.height : geo.size.width
            let fill = max(7, full * CGFloat(model.value))
            ZStack(alignment: vertical ? .bottom : .leading) {
                Capsule().fill(Color.white.opacity(0.26))
                Capsule().fill(Color.white)
                    .shadow(color: .black.opacity(0.18), radius: 0.5)
                    .frame(width: vertical ? nil : fill, height: vertical ? fill : nil)
            }
        }
        .frame(width: vertical ? 7 : nil, height: vertical ? nil : 7)
    }
}

private extension View {
    @ViewBuilder
    func hudSurface() -> some View {
        if #available(macOS 26.0, *) {
            self
        } else {
            background(Capsule().fill(.ultraThinMaterial))
                .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
        }
    }
}
