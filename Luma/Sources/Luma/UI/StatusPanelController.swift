import AppKit
import SwiftUI

private struct MenuPanel: View {
    @ObservedObject var delegate: AppDelegate

    var body: some View {
        Group {
            if let model = delegate.panelModel {
                PopoverView(model: model, openSettings: delegate.showSettings,
                            close: delegate.closePanel)
            } else {
                ProgressView()
                    .frame(width: PopoverView.width, height: 100)
            }
        }
    }
}

final class StatusPanelController: NSObject, NSPopoverDelegate {
    private weak var delegate: AppDelegate?
    private let popover = NSPopover()
    private let hosting: NSHostingController<MenuPanel>
    /// The app the user was in when the panel opened, to hand focus back to.
    private var previousApp: NSRunningApplication?

    var isVisible: Bool { popover.isShown }

    init(delegate: AppDelegate) {
        self.delegate = delegate
        hosting = NSHostingController(rootView: MenuPanel(delegate: delegate))
        super.init()
        hosting.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
    }

    func toggle(relativeTo button: NSStatusBarButton) {
        if isVisible {
            close()
            return
        }
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        // A status-item click does not activate an accessory app automatically.
        // Activate before showing so native controls use their active appearance.
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        hosting.view.window?.makeKey()
        delegate?.panelDidOpen()
    }

    func close() {
        guard isVisible else { return }
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        delegate?.panelDidClose()
        let previous = previousApp
        previousApp = nil
        // Closed with Esc or the icon, Luma would stay the active app with no
        // window, swallowing the user's next keystrokes. Hand focus back,
        // unless they clicked into another app (already inactive) or Luma
        // has a real window up (Settings, an alert).
        // One turn later: with Reduce Motion this arrives synchronously inside
        // the close, before a caller such as Settings has put its window up.
        DispatchQueue.main.async {
            guard NSApp.isActive, NSApp.modalWindow == nil,
                  !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) else { return }
            if let previous, !previous.isTerminated { previous.activate() } else { NSApp.hide(nil) }
        }
    }
}

