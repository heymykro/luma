import AppKit
import CoreGraphics
import SwiftUI

/// Menu-bar-only entry point. AppKit owns the status item and native popover;
/// SwiftUI owns the controls inside it.
@main
enum LumaApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var panelModel: AppModel?
    @Published private(set) var trayImage = TrayIcon.image(brightness: 0.5, paused: false) {
        didSet {
            statusItem?.button?.image = trayImage
            model?.logo.image = trayImage
        }
    }
    @Published private(set) var trayAccessibilityValue = "50 percent average brightness" {
        didSet { statusItem?.button?.setAccessibilityValue(trayAccessibilityValue) }
    }

    private var store: Store!
    private var controller: BrightnessController!
    private var model: AppModel!
    private var statusItem: NSStatusItem!
    private var statusPanel: StatusPanelController!
    private var settingsWindow: SettingsWindowController?
    private var rightClickMonitor: Any?
    private var keyTap: KeyTap!
    private var hud: HUDController!
    private var hotplug: HotplugWatcher!
    private var configWatcher: ConfigWatcher?
    private var duplicateInstance = false
    private var panelTimer: Timer?
    /// A luma:// command that arrived before the first display scan.
    private var pendingCommand: LumaCommand?
    private var warmthTimer: Timer?
    private var hotkeys: Hotkeys!
    private var lastPanelSignature: [CGDirectDisplayID: Float] = [:]

    private var iconTimer: Timer?
    private var animatedRays: Float = 6
    private var animatedMode = TrayIcon.Mode.sun
    private var targetRays: Float = 6
    private var sunrising = false
    /// Set while the panel is due to drop open after a launch by hand; any
    /// earlier open or close of the panel cancels it.
    private var presentOnLaunch = false
    /// The earliest the launch panel may drop: just after the sunrise starts.
    private var launchOpenNotBefore = Date()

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
            return
        }
        // luma:// URL scheme (Shortcuts "Open URL", Raycast, scripts). Installed
        // this early because a URL that launches Luma is delivered before
        // applicationDidFinishLaunching; it is held until the displays exist.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURLEvent(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !duplicateInstance else { return }
        store = Store()
        controller = BrightnessController(store: store, ddc: DDCWorker())
        hud = HUDController(store: store, controller: controller)
        hud.showDimSetting = { [weak self] in
            self?.model.requestedSettingsPage = "displays"
            self?.model.spotlightSetting = "subZero"
            self?.showSettings()
        }
        model = AppModel(store: store, controller: controller)
        panelModel = model
        installStatusItem()
        installApplicationMenu()
        statusPanel = StatusPanelController(delegate: self)

        // UI mirror: engine threads mutate the store, UI re-reads on main and
        // the menu bar icon redraws from the new average brightness.
        store.onChange = { [weak self] in
            guard let self else { return }
            self.model.refresh()
            self.refreshIcon()
            if self.presentOnLaunch, !self.store.displays.get().isEmpty { self.presentLaunchPanel() }
            if let command = self.pendingCommand, !self.store.displays.get().isEmpty {
                self.pendingCommand = nil
                if self.store.settings.get().automationEnabled { self.run(command) }
            }
        }
        model.onAdjust = { [weak self] in self?.refreshIcon() }
        model.axTrusted = Accessibility.trusted
        model.launchAtLogin = LaunchAtLogin.isEnabled
        refreshIcon()

        #if DEBUG
        if CommandLine.arguments.contains("--show-settings") {
            DispatchQueue.main.async { [weak self] in self?.showSettings() }
        } else if CommandLine.arguments.contains("--show-controls") {
            DispatchQueue.main.async { [weak self] in self?.openControls() }
        }
        #endif

        // Initial display scan (serialized off the main thread).
        controller.scheduleRescan()

        // Warmth: paint now, then follow the schedule's fade minute by minute.
        // `.common` so the tick still lands while a slider is being dragged.
        let launch = store.settings.get()
        if launch.reduceDither { Dither.set(enabled: false) }
        model.applyWarmth(force: true)
        let warmthTimer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            self?.model.applyWarmth()
            self?.controller.repinFlickerFree()
            // Bounds any gamma reset nothing announced (another app restoring
            // ColorSync). Writes only where Luma has a dim or tint in place.
            self?.repaintGammaOnce()
        }
        warmthTimer.tolerance = 10
        RunLoop.main.add(warmthTimer, forMode: .common)
        self.warmthTimer = warmthTimer

        hotkeys = Hotkeys { [weak self] index in
            guard let self, Warmth.presets.indices.contains(index) else { return }
            self.model.applyPreset(Warmth.presets[index])
        }
        model.hotkeys = hotkeys
        model.applyPresetHotkeys(launch)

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
            self?.repaintGamma()
        }
        // macOS resets gamma tables on display wake and on mode changes too,
        // and neither is a topology change that triggers a rescan. The second
        // pass is for a reset that lands after the notification.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.repaintGamma() }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.repaintGamma() }

        // Brightness key interception (waits for the Accessibility grant).
        keyTap = KeyTap(store: store, controller: controller, hud: hud)
        keyTap.onAXChanged = { [weak self] trusted in self?.model.axTrusted = trusted }
        // The brightness keys with the warmth modifier (⌃ to start with).
        keyTap.onWarmthStep = { [weak self] delta in
            guard let self else { return }
            self.hud.showWarmth(level: self.model.setKeyWarmth(self.model.keyWarmth + delta))
        }
        hud.setWarmth = { [weak self] level in self?.model.setKeyWarmth(level) ?? 0 }
        keyTap.onTripped = { [weak self] in
            Log.note("key tap breaker tripped — keyboard control paused")
            self?.model.refresh()
            self?.refreshIcon()
        }
        keyTap.start()

        // Ad-hoc signed and outside the App Store, so nothing tells a user
        // their build is stale. One quiet check a day; silent unless there's news.
        Updater.startPeriodicChecks()

        // First light. Opened by hand (Finder, Spotlight, the Dock), the sun rises
        // in the menu bar and then the panel drops, so it is plain Luma is running.
        // Started at login, or by a luma:// link, it stays quiet. The very first
        // run always gets the sunrise.
        let byHand = !LaunchAtLogin.startedByLogin(event: NSAppleEventManager.shared().currentAppleEvent)
        if byHand || !store.settings.get().hasOnboarded {
            sunrise()
        }
        if byHand, pendingCommand == nil {
            // The panel drops with a greeting while the sun rises in the menu bar;
            // the greeting lifts away and the rows rise in.
            // It waits for the first display scan, so it opens at its final height; a
            // slow or silent monitor still gets the panel after 1.5 s.
            presentOnLaunch = true
            launchOpenNotBefore = Date().addingTimeInterval(0.3)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.presentLaunchPanel(force: true)
            }
        }

        // Hot-reload: apply hand-edits to settings.json live (config as API).
        configWatcher = ConfigWatcher(directory: ConfigFiles.directory) { [weak self] in
            guard let self else { return }
            let current = self.store.settings.get()
            // Only a foreign edit: Luma's own save also fires this watcher.
            if let disk = self.store.settingsEditedOnDisk(), disk != current {
                Log.note("settings.json changed on disk — reloading")
                for display in self.store.displays.get() {
                    guard let uuid = display.uuid else { continue }
                    let wasExcluded = current.excluded.contains(uuid)
                    let isExcluded = disk.excluded.contains(uuid)
                    if wasExcluded != isExcluded {
                        self.controller.setExcluded(id: display.id, excluded: isExcluded)
                    }
                }
                if disk.flickerFree != current.flickerFree {
                    self.controller.setFlickerFree(disk.flickerFree)
                }
                if disk.reduceDither != current.reduceDither {
                    Dither.set(enabled: !disk.reduceDither)
                }
                if disk.presetHotkeys != current.presetHotkeys || disk.presetModifiers != current.presetModifiers {
                    self.model.applyPresetHotkeys(disk)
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
            self.model.applyWarmth()
            self.model.reloadProfiles()
            self.model.refresh()
        }
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, withReply: NSAppleEventDescriptor) {
        guard let string = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: string), let command = LumaCommand.parse(url) else { return }
        guard store != nil, !store.displays.get().isEmpty else {
            pendingCommand = command   // launched by this URL; replayed after the first scan
            return
        }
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
            model.applyProfile(name)
        case .pause(let on):
            store.paused.set(on ?? !store.paused.get())
            refreshIcon()
            store.notifyChanged()
        case .warm(let level, let on):
            model.setWarmth(level: level, on: on)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard statusPanel != nil else { return false }
        if !statusPanel.isVisible { openControls() }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let rightClickMonitor { NSEvent.removeMonitor(rightClickMonitor) }
        store?.flushSettings()
        store?.flushLevels()
        controller?.prepareToQuit()
    }

    /// Gamma repaint off the main thread (it takes the engine lock).
    private func repaintGammaOnce() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.controller.reassert() }
    }

    private func repaintGamma() {
        model.applyWarmth()
        repaintGammaOnce()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.repaintGammaOnce() }
    }

    @objc func showSettings() {
        presentOnLaunch = false
        statusPanel.close()
        model.refresh()
        model.launchAtLogin = LaunchAtLogin.isEnabled
        if settingsWindow == nil { settingsWindow = SettingsWindowController(model: model) }
        settingsWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Menu-bar panel

    func panelDidOpen() {
        guard panelTimer == nil else { return }

        lastPanelSignature = [:]
        refreshOpenPanel()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.refreshOpenPanel()
        }
        RunLoop.main.add(timer, forMode: .common)
        panelTimer = timer
    }

    /// Drop the panel with the greeting, once: when the displays are known (or
    /// `force`, after the wait), never before `launchOpenNotBefore`.
    private func presentLaunchPanel(force: Bool = false) {
        guard presentOnLaunch, force || !store.displays.get().isEmpty else { return }
        let wait = launchOpenNotBefore.timeIntervalSinceNow
        if wait > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.presentLaunchPanel(force: force) }
            return
        }
        model.greeting = Greeting.now()
        openControls()   // togglePanel clears presentOnLaunch, so this runs once
        DispatchQueue.main.asyncAfter(deadline: .now() + Greeting.hold) { [weak self] in
            guard let self, self.model.greeting != nil else { return }
            withAnimation(.easeInOut(duration: 0.45)) { self.model.greeting = nil }
        }
    }

    func panelDidClose() {
        panelTimer?.invalidate()
        panelTimer = nil
        // Closed while greeting: the welcome note was never on screen, so it stays
        // for next time, and the next open is the plain panel.
        let wasGreeting = model?.greeting != nil
        model?.greeting = nil
        // The welcome note is retired here, while the panel is off screen.
        if let model, !wasGreeting, model.axTrusted, !model.settings.hasOnboarded {
            model.updateSettings { $0.hasOnboarded = true }
        }
    }

    func closePanel() { statusPanel?.close() }

    func setTrayHover(_ hovering: Bool) {
        if hovering {
            // Measure the strip from the item's own window: right on a plain
            // display, under a notch and under a camera island alike.
            let measured = statusItem?.button?.window?.frame.height ?? 0
            store?.menuBarStrip.set(max(measured, NSStatusBar.system.thickness, 28))
        }
        store?.overTray.set(hovering)
        keyTap?.setScrollTapEnabled(hovering)
    }

    private func installApplicationMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Luma")
        let settings = menuItem("Settings…", #selector(showSettings))
        settings.keyEquivalent = ","
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        let quit = menuItem("Quit Luma", #selector(quitFromMenu))
        quit.keyEquivalent = "q"
        appMenu.addItem(quit)
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"),
                                     ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
                                     ("Select All", "selectAll:", "a")] {
            editMenu.addItem(NSMenuItem(title: title, action: Selector(action), keyEquivalent: key))
        }
        editItem.submenu = editMenu
        main.addItem(editItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    private func installStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = statusItem.button else { return }
        button.image = trayImage
        button.target = self
        button.action = #selector(statusItemClicked)
        button.sendAction(on: [.leftMouseUp])
        button.setAccessibilityLabel("Luma")
        button.setAccessibilityValue(trayAccessibilityValue)
        button.setAccessibilityHelp("Open brightness controls; right-click for quick actions")
        button.addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
        rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseUp) {
            [weak self, weak button] event in
            guard let self, let button, event.window === button.window,
                  button.bounds.contains(button.convert(event.locationInWindow, from: nil)) else {
                return event
            }
            self.showQuickActions(relativeTo: button)
            return nil
        }
    }

    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { setTrayHover(true) }
    @objc(mouseExited:) func mouseExited(with event: NSEvent) { setTrayHover(false) }

    @objc private func statusItemClicked() {
        guard let button = statusItem.button else { return }
        togglePanel(relativeTo: button)
    }

    private func showQuickActions(relativeTo button: NSStatusBarButton) {
        presentOnLaunch = false
        statusPanel.close()
        statusItem.menu = quickActionsMenu()
        button.performClick(nil)
        statusItem.menu = nil
    }

    private func togglePanel(relativeTo button: NSStatusBarButton) {
        presentOnLaunch = false
        if statusPanel.isVisible { statusPanel.close(); return }
        controller.refreshAppleLevels()
        controller.scheduleRescan()
        model.refresh()
        model.launchAtLogin = LaunchAtLogin.isEnabled
        if let screen = button.window?.screen {
            model.panelMaxHeight = max(240, screen.visibleFrame.height - 12)
        }
        statusPanel.toggle(relativeTo: button)
    }

    private func quickActionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let title = NSMenuItem(title: "Luma \(Diagnostics.appVersion)", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(menuItem("Open Controls", #selector(openControls)))
        menu.addItem(menuItem("Settings…", #selector(showSettings)))

        let levels = NSMenu()
        levels.autoenablesItems = false
        for (title, value) in [("25%", 0.25), ("50%", 0.5), ("75%", 0.75), ("100%", 1.0)] {
            let item = menuItem(title, #selector(setQuickBrightness(_:)))
            item.representedObject = NSNumber(value: value)
            levels.addItem(item)
        }
        let allDisplays = NSMenuItem(title: "All Displays", action: nil, keyEquivalent: "")
        allDisplays.submenu = levels
        menu.addItem(allDisplays)

        // Warmth presets: the same five as the 1–5 preset shortcuts.
        let warmth = NSMenu()
        warmth.autoenablesItems = false
        for (index, preset) in Warmth.presets.enumerated() {
            let item = menuItem(preset.name, #selector(applyQuickWarmth(_:)))
            item.tag = index
            item.state = model.selectedPreset == preset.name ? .on : .off
            warmth.addItem(item)
        }
        let warmthItem = NSMenuItem(title: "Warmth", action: nil, keyEquivalent: "")
        warmthItem.submenu = warmth
        menu.addItem(warmthItem)

        // Saved presets (brightness and warmth together) live here rather than
        // in the panel, which stays two sliders.
        let presets = NSMenu()
        presets.autoenablesItems = false
        for name in model.profileNames {
            let item = menuItem(name, #selector(applyQuickPreset(_:)))
            item.representedObject = name
            presets.addItem(item)
        }
        if !model.profileNames.isEmpty { presets.addItem(.separator()) }
        presets.addItem(menuItem("Save Current Levels…", #selector(saveQuickPreset)))
        presets.addItem(menuItem("Manage Presets…", #selector(manageQuickPresets)))
        let presetsItem = NSMenuItem(title: "Presets", action: nil, keyEquivalent: "")
        presetsItem.submenu = presets
        menu.addItem(presetsItem)
        menu.addItem(.separator())

        // The title carries the state, so a pause Luma applied itself (after
        // repeated input stalls) has a visible way back.
        let pause = menuItem(store.paused.get() ? "Resume Keyboard & Scroll Control"
                                                : "Pause Keyboard & Scroll Control",
                             #selector(toggleQuickPause))
        menu.addItem(pause)
        menu.addItem(menuItem("Refresh Displays", #selector(refreshQuickDisplays)))
        menu.addItem(menuItem("Copy Diagnostics", #selector(copyQuickDiagnostics)))
        menu.addItem(menuItem("Check for Updates…", #selector(checkQuickUpdates)))
        menu.addItem(.separator())
        let quit = menuItem("Quit Luma", #selector(quitFromMenu))
        quit.keyEquivalent = "q"
        menu.addItem(quit)
        return menu
    }

    private func menuItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func openControls() {
        guard let button = statusItem.button else { return }
        togglePanel(relativeTo: button)
    }

    @objc private func setQuickBrightness(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? NSNumber else { return }
        controller.applyAll(value: value.floatValue)
    }

    @objc private func applyQuickPreset(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String { model.applyProfile(name) }
    }
    @objc private func applyQuickWarmth(_ sender: NSMenuItem) {
        guard Warmth.presets.indices.contains(sender.tag) else { return }
        model.applyPreset(Warmth.presets[sender.tag])
    }
    @objc private func saveQuickPreset() { model.saveProfileDialog() }
    @objc private func manageQuickPresets() {
        model.requestedSettingsPage = "displays"
        showSettings()
    }
    @objc private func toggleQuickPause() { model.setPaused(!store.paused.get()) }
    @objc private func refreshQuickDisplays() { controller.scheduleRescan() }
    @objc private func copyQuickDiagnostics() { Diagnostics.copyToClipboard(store: store) }
    @objc private func checkQuickUpdates() { Updater.checkNow() }
    @objc private func quitFromMenu() { NSApp.terminate(nil) }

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
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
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
                    self.iconTimer = nil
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
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            iconTimer?.invalidate()
            iconTimer = nil
            sunrising = false
            let state = TrayIcon.state(brightness: average, paused: paused)
            animatedRays = state.rays
            animatedMode = state.mode
            trayImage = TrayIcon.image(brightness: average, paused: paused)
        }
        trayAccessibilityValue = paused
            ? "Paused"
            : "\(Int((average * 100).rounded())) percent average brightness"
        guard !sunrising, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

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
