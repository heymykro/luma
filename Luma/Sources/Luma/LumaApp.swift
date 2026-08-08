import AppKit
import CoreGraphics
import SwiftUI

/// Menu-bar-only entry point. SwiftUI owns the system window so macOS can
/// supply its native menu-bar presentation and Liquid Glass surface.
@main
struct LumaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(delegate: delegate)
        } label: {
            Image(nsImage: delegate.trayImage)
                .accessibilityLabel("Luma")
                .accessibilityValue(delegate.trayAccessibilityValue)
                .onHover { delegate.setTrayHover($0) }
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuPanel: View {
    @ObservedObject var delegate: AppDelegate

    @ViewBuilder
    var body: some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(
                    .regular.interactive(),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .padding(8)
                .containerBackground(.clear, for: .window)
        } else if #available(macOS 15.0, *) {
            content.containerBackground(.regularMaterial, for: .window)
        } else {
            content
        }
    }

    private var content: some View {
        Group {
            if let model = delegate.panelModel {
                PopoverView(model: model)
            } else {
                ProgressView()
                    .frame(width: 304, height: 100)
            }
        }
        .onAppear { delegate.panelDidOpen() }
        .onDisappear { delegate.panelDidClose() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var panelModel: AppModel?
    @Published private(set) var trayImage = TrayIcon.image(brightness: 0.5, paused: false)
    @Published private(set) var trayAccessibilityValue = "50 percent average brightness"

    private var store: Store!
    private var controller: BrightnessController!
    private var model: AppModel!
    private var keyTap: KeyTap!
    private var hud: HUDController!
    private var hotplug: HotplugWatcher!
    private var configWatcher: ConfigWatcher?
    private var duplicateInstance = false
    private var panelTimer: Timer?
    private var lastPanelSignature: [CGDirectDisplayID: Float] = [:]

    private var iconTimer: Timer?
    private var animatedRays: Float = 6
    private var animatedMode = TrayIcon.Mode.sun
    private var targetRays: Float = 6
    private var sunrising = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Two instances = two event taps = double brightness steps.
        let me = ProcessInfo.processInfo.processIdentifier
        let anotherInstance = NSRunningApplication.runningApplications(
            withBundleIdentifier: Bundle.main.bundleIdentifier ?? "app.getluma.Luma"
        ).contains { $0.processIdentifier != me }
        if anotherInstance {
            duplicateInstance = true
            NSLog("[luma] already running — exiting")
            NSApp.terminate(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !duplicateInstance else { return }
        store = Store()
        controller = BrightnessController(store: store, ddc: DDCWorker())
        hud = HUDController(store: store, controller: controller)
        model = AppModel(store: store, controller: controller)
        panelModel = model

        // UI mirror: engine threads mutate the store, UI re-reads on main and
        // the menu bar icon redraws from the new average brightness.
        store.onChange = { [weak self] in
            self?.model.refresh()
            self?.refreshIcon()
        }
        model.onAdjust = { [weak self] in self?.refreshIcon() }
        model.axTrusted = Accessibility.trusted
        model.launchAtLogin = LaunchAtLogin.isEnabled
        refreshIcon()

        // Initial display scan (serialized off the main thread).
        controller.scheduleRescan()

        // Hotplug: re-scan after topology settles (DDC handles go stale).
        hotplug = HotplugWatcher { [weak self] removed in
            self?.controller.scheduleRescan(removedIDs: removed)
        }

        // Sleep/wake: DDC handles go stale and panels may reset to factory
        // brightness with no CG event — proactively heal on wake instead of
        // waiting for the user's first (silently-dropped) adjustment.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Log.note("system woke")
            self?.controller.healAfterWake()
        }

        // Brightness key interception (waits for the Accessibility grant).
        keyTap = KeyTap(store: store, controller: controller, hud: hud)
        keyTap.onAXChanged = { [weak self] trusted in self?.model.axTrusted = trusted }
        keyTap.start()

        // Ad-hoc signed and outside the App Store, so nothing tells a user
        // their build is stale. One quiet check a day; silent unless there's news.
        Updater.startPeriodicChecks()

        // luma:// URL scheme (Shortcuts "Open URL", Raycast, scripts).
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURLEvent(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )

        // First light: the sun rises in the menu bar. MenuBarExtra deliberately
        // has no public programmatic-open API, so macOS owns presentation.
        if !store.settings.get().hasOnboarded {
            sunrise()
        }

        // Hot-reload: apply hand-edits to settings.json live (config as API).
        configWatcher = ConfigWatcher(directory: ConfigFiles.directory) { [weak self] in
            guard let self else { return }
            let current = self.store.settings.get()
            if let disk = ConfigFiles.load(Settings.self, from: ConfigFiles.settings), disk != current {
                Log.note("settings.json changed on disk — reloading")
                for display in self.store.displays.get() {
                    guard let uuid = display.uuid else { continue }
                    let wasExcluded = current.excluded.contains(uuid)
                    let isExcluded = disk.excluded.contains(uuid)
                    if wasExcluded != isExcluded {
                        self.controller.setExcluded(id: display.id, excluded: isExcluded)
                    }
                }
                if disk.subZero != current.subZero {
                    var other = disk
                    other.subZero = current.subZero
                    self.store.updateSettings(other)
                    self.controller.setSubZero(disk.subZero)
                } else {
                    self.store.updateSettings(disk)
                }
            }
            _ = self.store.reloadLevelsFromDisk()
            // Profiles are loaded on demand; republishing makes external edits
            // appear in the open menu without maintaining a second cache.
            self.model.refresh()
        }
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, withReply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: string), let command = LumaCommand.parse(url) else { return }
        guard store.settings.get().automationEnabled else {
            Log.note("ignored luma:// command while automation is disabled")
            return
        }
        run(command)
    }

    /// Execute a parsed command from any source (URL scheme today).
    func run(_ command: LumaCommand) {
        switch command {
        case .setAll(let v):
            controller.applyAll(value: v)
        case .setDisplay(let uuid, let v):
            if let id = store.displays.get().first(where: { $0.uuid == uuid })?.id {
                controller.apply(id: id, value: v)
                store.notifyChanged()
            }
        case .step(let up):
            if let value = controller.adjust(delta: up ? 1.0 / 16 : -1.0 / 16, invertRouting: false) {
                hud.show(value: value)
            }
        case .profile(let name):
            controller.applyProfile(name)
        case .pause(let on):
            store.paused.set(on ?? !store.paused.get())
            refreshIcon()
            store.notifyChanged()
        case .warm(let level, let on):
            let status = NightShift.status()
            if let level { NightShift.setStrength(level) }
            NightShift.setWarmth(
                on: on ?? !(status?.isWarm ?? false),
                scheduled: status.map { $0.mode != .manual } ?? false
            )
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.flushLevels()
    }

    // MARK: - System menu-bar panel

    func panelDidOpen() {
        guard panelTimer == nil, let model, let controller else { return }
        controller.refreshAppleLevels()
        controller.scheduleRescan()
        model.refresh()
        model.refreshWarmth()
        model.launchAtLogin = LaunchAtLogin.isEnabled
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            model.panelMaxHeight = max(240, screen.visibleFrame.height - 12)
        }

        lastPanelSignature = [:]
        refreshOpenPanel()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshOpenPanel()
        }
        RunLoop.main.add(timer, forMode: .common)
        panelTimer = timer
    }

    func panelDidClose() {
        panelTimer?.invalidate()
        panelTimer = nil
    }

    func setTrayHover(_ hovering: Bool) {
        store?.overTray.set(hovering)
    }

    private func refreshOpenPanel() {
        controller.refreshAppleLevels()
        let signature = Dictionary(uniqueKeysWithValues:
            store.displays.get().map { ($0.id, $0.brightness) })
        guard signature != lastPanelSignature else { return }
        lastPanelSignature = signature
        model.refresh()
        refreshIcon()
    }

    // MARK: - Menu-bar icon

    private func currentAverage() -> Float {
        let active = store.displays.get().filter { !$0.excluded && $0.backend != .none }
        return active.isEmpty ? 0.5 : active.map(\.brightness).reduce(0, +) / Float(active.count)
    }

    private func sunrise() {
        sunrising = true
        animatedMode = .sun
        animatedRays = TrayIcon.maxRays
        trayImage = TrayIcon.frame(rayFloat: 0, mode: .sun, sweep: 0)

        let target = TrayIcon.state(brightness: currentAverage(), paused: false).rays
        let sweepDuration = 0.75, settleDuration = 0.45
        let start = Date()
        iconTimer?.invalidate()
        iconTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) {
            [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let elapsed = Date().timeIntervalSince(start)
            if elapsed < sweepDuration {
                let eased = Float(1 - pow(1 - elapsed / sweepDuration, 3))
                self.trayImage = TrayIcon.frame(
                    rayFloat: TrayIcon.maxRays, mode: .sun, sweep: eased
                )
            } else {
                let progress = min(1, (elapsed - sweepDuration) / settleDuration)
                let eased = Float(progress * progress * (3 - 2 * progress))
                self.animatedRays = TrayIcon.maxRays + (target - TrayIcon.maxRays) * eased
                self.trayImage = TrayIcon.frame(
                    rayFloat: max(0.001, self.animatedRays), mode: .sun
                )
                if progress >= 1 {
                    timer.invalidate()
                    self.animatedRays = target
                    self.sunrising = false
                    self.refreshIcon()
                }
            }
        }
    }

    private func refreshIcon() {
        let average = currentAverage()
        let paused = store.paused.get()
        trayAccessibilityValue = paused
            ? "Paused"
            : "\(Int((average * 100).rounded())) percent average brightness"
        guard !sunrising else { return }

        let (target, mode) = TrayIcon.state(brightness: average, paused: paused)
        targetRays = target
        guard mode == animatedMode else {
            iconTimer?.invalidate()
            iconTimer = nil
            animatedMode = mode
            animatedRays = target
            trayImage = TrayIcon.image(brightness: average, paused: paused)
            return
        }
        guard abs(target - animatedRays) > 0.01, iconTimer == nil else { return }

        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let delta = self.targetRays - self.animatedRays
            guard abs(delta) > 0.02 else {
                self.animatedRays = self.targetRays
                self.trayImage = TrayIcon.image(
                    brightness: self.currentAverage(), paused: self.store.paused.get()
                )
                timer.invalidate()
                self.iconTimer = nil
                return
            }
            self.animatedRays += delta * 0.35
            self.trayImage = TrayIcon.frame(
                rayFloat: self.animatedRays, mode: self.animatedMode
            )
        }
        RunLoop.main.add(timer, forMode: .common)
        iconTimer = timer
    }
}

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
