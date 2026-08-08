import AppKit
import SwiftUI

/// Adaptive popover vibrancy as a SwiftUI background, so the whole panel is one
/// auto-sized view; oversized content scrolls within the current screen.
struct HUDBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        v.wantsLayer = true
        v.layer?.cornerRadius = 22
        v.layer?.cornerCurve = .continuous
        v.layer?.masksToBounds = true
        return v
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The tray popover: a non-activating panel (never steals focus from the app
/// you're in — the reason this isn't an NSPopover) with adaptive popover
/// vibrancy, shown under the status item, hidden on any outside click.
final class PopoverPanel: NSPanel {
    private let model: AppModel
    private var clickMonitor: Any?
    private var keyMonitor: Any?
    private var refreshTimer: Timer?
    /// Fired ~4x/sec while the panel is open so the sliders track brightness
    /// changed by anything (keys, knob, Control Center, auto-brightness) —
    /// the same live-mirror trick macOS Control Center uses.
    var onTick: (() -> Void)?

    init(model: AppModel) {
        self.model = model
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 304, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        becomesKeyOnlyIfNeeded = true

        // A hosting controller (not a hosting view) so the window follows the
        // SwiftUI content's size automatically.
        let controller = NSHostingController(
            rootView: PopoverView(model: model)
                .modifier(PanelSurface())
        )
        controller.sizingOptions = [.preferredContentSize]
        contentViewController = controller
    }

    /// Hold the top edge when the window sizes to its content on open, so the
    /// popover hangs from the menu bar rather than being centred on its origin.
    override func setContentSize(_ size: NSSize) {
        let top = frame.maxY
        let nextSize = frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        let nextFrame = NSRect(x: frame.minX, y: top - nextSize.height,
                               width: nextSize.width, height: nextSize.height)
        super.setFrame(nextFrame, display: isVisible, animate: false)
    }

    /// Toggle below the status item button.
    func toggle(relativeTo button: NSStatusBarButton) {
        if isVisible {
            close()
            return
        }
        if let screen = button.window?.screen {
            model.panelMaxHeight = max(240, screen.visibleFrame.height - 12)
        }
        layoutIfNeeded()
        if let buttonWindow = button.window {
            let buttonFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            let size = frame.size
            var x = buttonFrame.midX - size.width / 2
            if let screen = buttonWindow.screen {
                x = min(max(x, screen.visibleFrame.minX + 8), screen.visibleFrame.maxX - size.width - 8)
            }
            setFrameTopLeftPoint(NSPoint(x: x, y: buttonFrame.minY - 6))
        }
        orderFrontRegardless()

        // Live-mirror brightness while open.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.onTick?() }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer

        // Hide on any click outside the panel (the panel never becomes main,
        // so there is no resign notification to lean on).
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            self?.close()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            self?.close()
            return nil
        }
    }

    override func close() {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        refreshTimer?.invalidate()
        refreshTimer = nil
        orderOut(nil)
    }
}

private struct PanelSurface: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(
                .regular,
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
        } else {
            content
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(0.92)))
                .background(HUDBackground())
        }
    }
}
