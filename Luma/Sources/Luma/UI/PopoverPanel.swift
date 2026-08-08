import AppKit
import SwiftUI

/// Native tray popover. AppKit owns its Liquid Glass surface, positioning,
/// focus, animation, and transient dismissal behavior.
final class PopoverPanel: NSObject, NSPopoverDelegate {
    private let model: AppModel
    private let popover = NSPopover()
    private var refreshTimer: Timer?
    var isVisible: Bool { popover.isShown }

    /// Fired ~4x/sec while the panel is open so the sliders track brightness
    /// changed by anything (keys, knob, Control Center, auto-brightness) —
    /// the same live-mirror trick macOS Control Center uses.
    var onTick: (() -> Void)?

    init(model: AppModel) {
        self.model = model
        super.init()

        let controller = NSHostingController(
            rootView: PopoverView(model: model)
        )
        controller.sizingOptions = [.preferredContentSize]
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
    }

    /// Toggle below the status item using AppKit's standard anchor geometry.
    func toggle(relativeTo button: NSStatusBarButton) {
        if isVisible {
            close()
            return
        }
        if let screen = button.window?.screen {
            model.panelMaxHeight = max(240, screen.visibleFrame.height - 12)
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)

        // Live-mirror brightness while open.
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.onTick?() }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func close() {
        popover.performClose(nil)
        stopRefreshing()
    }

    func popoverDidClose(_ notification: Notification) {
        stopRefreshing()
    }

    private func stopRefreshing() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }
}
