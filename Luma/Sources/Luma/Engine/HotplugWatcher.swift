import AppKit
import CoreGraphics

/// CGDisplayRegisterReconfigurationCallback with a debounce: rescan only
/// after 1.5s pass with no further topology events. Removed/disabled ids are
/// collected across the window so a fast unplug+replug (one coalesced rescan,
/// same display id) still counts as a reconnect for brightness restore.
final class HotplugWatcher {
    private let onSettled: (Set<CGDirectDisplayID>) -> Void
    private let pending = Locked<Set<CGDirectDisplayID>>([])
    private let debounce = Locked<DispatchWorkItem?>(nil)

    init(onSettled: @escaping (Set<CGDirectDisplayID>) -> Void) {
        self.onSettled = onSettled
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback({ id, flags, userInfo in
            guard let userInfo else { return }
            let watcher = Unmanaged<HotplugWatcher>.fromOpaque(userInfo).takeUnretainedValue()
            watcher.event(id: id, flags: flags)
        }, refcon)
    }

    private func event(id: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        if flags.contains(.beginConfigurationFlag) { return }
        // Everything that changes list membership: hotplug, enable/disable,
        // and mirror toggles (mirrored displays are filtered out of the list).
        let topology: CGDisplayChangeSummaryFlags = [
            .addFlag, .removeFlag, .enabledFlag, .disabledFlag, .mirrorFlag, .unMirrorFlag,
        ]
        guard !flags.intersection(topology).isEmpty else { return }
        if !flags.intersection([.removeFlag, .disabledFlag]).isEmpty {
            pending.withLock { _ = $0.insert(id) }
        }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let removed = self.pending.withLock { removed -> Set<CGDirectDisplayID> in
                defer { removed.removeAll() }
                return removed
            }
            self.onSettled(removed)
        }
        debounce.withLock { pending in
            pending?.cancel()
            pending = work
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }
}
