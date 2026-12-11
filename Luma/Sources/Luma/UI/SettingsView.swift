import AppKit
import SwiftUI

/// A single compact window, retained so reopening Settings keeps its page.
/// Carries the height the Settings column wants from SwiftUI to the window.
/// It remembers the last value, because the first page reports its height
/// during the window's very first layout, before anyone is listening; a
/// plain callback lost that report and left the window at its default size.
final class ColumnHeightSink: ObservableObject {
    private(set) var height: CGFloat = 0
    var onChange: ((CGFloat) -> Void)?
    /// True when the page is taller than the screen allows, so the window
    /// has stopped growing and the page has to scroll. Only then is a scroll
    /// bar shown; it is a steady state, so the bar never flickers in and out.
    @Published var scrolls = false

    func report(_ height: CGFloat) {
        self.height = height
        onChange?(height)
    }
}

final class SettingsWindowController: NSWindowController {
    private let sink: ColumnHeightSink

    init(model: AppModel) {
        let sink = ColumnHeightSink()
        self.sink = sink
        let hosting = NSHostingController(rootView: SettingsView(model: model, heightSink: sink))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Luma Settings" + (Diagnostics.buildFlavor.map { " — " + $0 } ?? "")
        // One surface: no title-bar strip. The brand sits where the title
        // was, and the window drags from anywhere on its background.
        // Not resizable: the window is always exactly as tall as the page it
        // is showing (see `fit`), so there is never empty space to drag out.
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        // The window is a sheet of glass (see `WindowGlass`): it has to be
        // see-through itself for the glass to have anything to show.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.setContentSize(NSSize(width: SettingsView.width, height: 520))
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        sink.onChange = { [weak self] in self?.fit($0) }
        fit(sink.height)
    }

    /// Every time Settings is brought up it is already the right height.
    override func showWindow(_ sender: Any?) {
        window?.layoutIfNeeded()
        fit(sink.height)
        super.showWindow(sender)
    }

    /// Make the window as tall as its page, keeping the top edge where it is.
    /// A page taller than the screen stops at the screen and scrolls.
    private func fit(_ contentHeight: CGFloat) {
        guard let window, contentHeight > 1 else { return }
        let available = (window.screen ?? NSScreen.main)?.visibleFrame
        let limit = (available?.height ?? 900) - 24
        let scrolls = contentHeight.rounded(.up) > limit
        if sink.scrolls != scrolls { sink.scrolls = scrolls }
        let size = NSSize(width: SettingsView.width, height: min(contentHeight.rounded(.up), limit))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        guard abs(frame.height - window.frame.height) > 0.5 else { return }
        frame.origin.x = window.frame.minX
        frame.origin.y = window.frame.maxY - frame.height
        if let available { frame.origin.y = max(frame.origin.y, available.minY) }
        guard window.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            window.setFrame(frame, display: true)
            return
        }
        // Through the animator, not `animate: true`: that variant blocks the
        // main thread for the whole resize and would freeze the page fade.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(frame, display: true)
        }
    }

    required init?(coder: NSCoder) { fatalError("Luma builds its UI in code") }
}

/// Settings in the panel's own language: one narrow column, a row of page
/// chips, and the same rounded cards with one row per setting.
/// Adds up the heights of the pieces of the Settings column, so the window
/// can be made exactly that tall.
private struct ColumnHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value += nextValue() }
}

private extension View {
    func countsTowardColumnHeight() -> some View {
        background(GeometryReader { Color.clear.preference(key: ColumnHeight.self, value: $0.size.height) })
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    /// Told the height the whole column wants, whenever it changes, and says
    /// back whether the page has to scroll.
    @ObservedObject var heightSink = ColumnHeightSink()

    static let width: CGFloat = 400

    enum Page: String, CaseIterable, Identifiable {
        case general, displays, warmth, more
        var id: Self { self }
        var title: String {
            switch self {
            case .general: return "General"
            case .displays: return "Displays"
            case .warmth: return "Warmth"
            case .more: return "More"
            }
        }
        var icon: String {
            switch self {
            case .general: return "slider.horizontal.3"
            case .displays: return "display.2"
            case .warmth: return "sun.horizon"
            case .more: return "ellipsis"
            }
        }
    }
    @State var page: Page = .general
    /// Whether the last page change went rightwards along the tabs.
    @State private var forward = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Notes the direction of travel before the page changes, so the
    /// outgoing and incoming pages know which way to move.
    private var pageSelection: Binding<Page> {
        Binding(get: { page }, set: { new in
            let order = Page.allCases
            forward = (order.firstIndex(of: new) ?? 0) >= (order.firstIndex(of: page) ?? 0)
            page = new
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                brand
                ChoiceChips(options: Page.allCases.map { ($0, $0.title) }, selection: pageSelection,
                            label: "Settings page", icon: { $0.icon }, tinted: true)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
            .countsTowardColumnHeight()
            // The window is sized to the page, so there is normally nothing
            // to scroll and no bar: one that comes and goes takes its width
            // out of the page each time, shifting everything. A page too tall
            // for the screen does scroll, and then the bar is there to say so.
            ScrollViewReader { scroller in
            ScrollView(showsIndicators: heightSink.scrolls) {
                // One page leaves as the next arrives, each with a short fade
                // and a nudge in the direction of travel. A ZStack so the two
                // overlap for that moment instead of stacking.
                ZStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 16) {
                        switch page {
                        case .general: general
                        case .displays: displays
                        case .warmth: warmth
                        case .more: more
                        }
                    }
                    .id(page)
                    .transition(reduceMotion ? .identity : .asymmetric(
                        insertion: .offset(x: forward ? 18 : -18).combined(with: .opacity),
                        removal: .offset(x: forward ? -18 : 18).combined(with: .opacity)))
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 16)
                .countsTowardColumnHeight()
            }
            .onChange(of: glowing) { on in
                guard on, let id = model.spotlightSetting ?? glowID else { return }
                withAnimation(.easeInOut(duration: 0.35)) { scroller.scrollTo(id, anchor: .center) }
            }
            }
        }
        .frame(width: Self.width)
        .bouncesOnlyWhenScrollable()
        .onPreferenceChange(ColumnHeight.self) { [heightSink] in heightSink.report($0) }
        // The same light the panel has, rising from the bottom of the window,
        // over the glass the whole window is made of.
        .background(alignment: .bottom) { WarmthGlow(model: model) }
        .background { WindowGlass() }
        .ignoresSafeArea(.container, edges: .top)
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(accent)
        .environment(\.lumaAccent, accent)
        .readableWhenWarm(model.warmthNow)
        .onAppear(perform: honorRequestedPage)
        .onChange(of: model.requestedSettingsPage) { _ in honorRequestedPage() }
    }

    /// Luma's own chrome is tinted with the colour warmth is set to (never
    /// paler than Golden, so it stays a colour), or the brand orange when off.
    var accent: Color {
        let s = model.settings
        guard s.warmthOn else { return .orange }
        return WarmthControls.swatch(max(s.warmth, Warmth.level(kelvin: 3400)),
                                     loss: Warmth.hueLoss(model.warmthNow))
    }

    /// Where a window title would be: the mark, the name, the version. The
    /// traffic lights sit over its left end.
    private var brand: some View {
        HStack(spacing: 6) {
            LiveLogoView(logo: model.logo)
            Text("Luma").font(.headline)
            Text(model.versionDisplay).font(.subheadline).foregroundStyle(Color.primary.opacity(0.72))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 40)
        .accessibilityElement(children: .combine)
    }

    /// Turning the schedule on also switches warmth on: a schedule that is
    /// armed but does nothing because warmth is off is the confusing case.
    private func setScheduled(_ on: Bool) {
        if on {
            model.setWarmthSchedule(.custom)
            if !model.settings.warmthOn { model.setWarmthOn(true) }
        } else {
            model.setWarmthSchedule(.always)
        }
    }

    /// The panel and tray menu can ask for a specific page ("displays").
    private func honorRequestedPage() {
        guard let raw = model.requestedSettingsPage, let requested = Page(rawValue: raw) else { return }
        page = requested
        model.requestedSettingsPage = nil
        // Point at one setting once the page has arrived, then let it go.
        guard let id = model.spotlightSetting else { return }
        model.spotlightSetting = nil
        glowID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { glowing = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { glowing = false }
    }
    @State private var glowID: String?
    @State private var glowing = false

    // MARK: - General

    @ViewBuilder var general: some View {
        SettingsGroup {
            SettingRow(title: "Launch at login", icon: "power") {
                toggle("Launch at login", Binding(get: { model.launchAtLogin }, set: {
                    _ = LaunchAtLogin.set(enabled: $0)
                    model.launchAtLogin = LaunchAtLogin.isEnabled
                }))
            }
            Divider()
            SettingRow(title: "Pause keyboard control",
                       caption: "macOS handles the brightness keys; sliders still work.",
                       icon: "pause.circle") {
                toggle("Pause keyboard control", Binding(get: { model.paused }, set: model.setPaused))
            }
        }
        SettingsGroup(title: "Brightness keys") {
            if !model.axTrusted {
                SettingRow(title: "Keys need Accessibility access",
                           caption: "Sliders work without it.", icon: "exclamationmark.triangle") {
                    Button("Allow…") {
                        if !Accessibility.prompt() { Accessibility.openSystemSettings() }
                    }
                    .buttonStyle(PillButtonStyle())
                }
                Divider()
            }
            ChoiceRow(title: "Keys adjust",
                      options: [(KeyMode.all, "All displays"), (KeyMode.underMouse, "Display under pointer")],
                      selection: setting(\.keyMode))
            Divider()
            ChoiceRow(title: "Hold to adjust the other way",
                      options: FlipModifier.allCases.map { ($0, "\($0.symbol) \($0.rawValue.capitalized)") },
                      selection: setting(\.flipModifier))
            Divider()
            ChoiceRow(title: "Hold to change warmth",
                      caption: warmthKeysCaption,
                      // The key that adjusts the other way can't also mean warmth, so it isn't
                      // offered (unless it's already chosen, so the choice still shows).
                      options: WarmthModifier.allCases
                          .filter { $0.modifier != model.settings.flipModifier || $0 == model.settings.warmthModifier }
                          .map { ($0, $0.modifier.map { "\($0.symbol) \($0.rawValue.capitalized)" } ?? "Off") },
                      selection: setting(\.warmthModifier))
            Divider()
            SettingRow(title: "F14 and F15 as brightness keys", icon: "keyboard") {
                toggle("F14 and F15 as brightness keys", setting(\.legacyFKeys))
            }
        }
        SettingsGroup(title: "On-screen indicator") {
            IndicatorPicker(position: setting(\.hudPosition))
        }
    }

    // MARK: - Displays

    @ViewBuilder var displays: some View {
        SettingsGroup(title: "Luma controls") {
            if model.displays.isEmpty {
                Text("No displays detected").foregroundStyle(Color.primary.opacity(0.72))
            }
            ForEach(Array(model.displays.enumerated()), id: \.element.id) { index, display in
                if index > 0 { Divider() }
                SettingRow(title: display.name, icon: display.builtin ? "laptopcomputer" : "display") {
                    toggle(display.name, Binding(get: { !display.excluded }, set: {
                        model.setDisplay(id: display.id, included: $0)
                    }))
                    .disabled(display.uuid == nil)
                }
            }
            Divider()
            Button("Refresh displays", action: model.refreshDisplays)
                .buttonStyle(PillButtonStyle())
        }
        SettingsGroup(title: "Dimming and display health") {
            SettingRow(title: "Dim below the minimum",
                       caption: "Keeps dimming in software past the display’s lowest step.",
                       icon: "moon") {
                toggle("Dim below the minimum", Binding(get: { model.settings.subZero }, set: model.setSubZero))
            }
            .spotlight(glowing && glowID == "subZero")
            .id("subZero")
            Divider()
            SettingRow(title: "Flicker-free built-in display",
                       caption: "Holds the display at its full brightness setting and dims in software instead. May use more battery.",
                       icon: "waveform.path") {
                toggle("Flicker-free built-in display",
                       Binding(get: { model.settings.flickerFree }, set: model.setFlickerFree))
            }
            Divider()
            SettingRow(title: "Reduce dithering",
                       caption: "Steadier pixels on every display. Smooth gradients may show faint bands.",
                       icon: "circle.grid.3x3") {
                toggle("Reduce dithering",
                       Binding(get: { model.settings.reduceDither }, set: model.setReduceDither))
            }
        }
        SettingsGroup(title: "Saved presets") {
            if model.profileNames.isEmpty {
                Text("Save every display’s brightness and the warmth together, then bring them back from the menu-bar icon’s right-click menu.")
                    .lumaCaption()
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.profileNames, id: \.self) { name in
                SettingRow(title: name, icon: "square.stack") {
                    Button("Apply") { model.applyProfile(name) }
                        .buttonStyle(PillButtonStyle())
                    Button { model.deleteProfileDialog(name) } label: { Image(systemName: "trash") }
                        .buttonStyle(PillButtonStyle(destructive: true))
                        .accessibilityLabel("Delete \(name)")
                        .help("Delete \(name)")
                }
                Divider()
            }
            Button("Save current levels…", action: model.saveProfileDialog)
                .buttonStyle(PillButtonStyle())
        }
    }

    // MARK: - Warmth

    @ViewBuilder var warmth: some View {
        let scheduled = model.settings.warmthSchedule != .always
        SettingsGroup(title: "Schedule") {
            // One plain switch for "is there a schedule at all". Off means
            // warmth simply follows its own switch; on means time decides.
            SettingRow(title: "Use a schedule",
                       caption: scheduled
                           ? "Warmth comes on and goes off by time of day, fading over 30 minutes. Its switch in the panel pauses it."
                           : "Off: warmth stays on for as long as its switch is on.",
                       icon: "clock") {
                toggle("Use a schedule", Binding(get: { scheduled }, set: setScheduled))
            }
            if scheduled {
                Divider()
                // The day, warm where warmth is on, with the engine's own fade.
                DayTimeline(window: model.warmWindow(model.settings), now: Self.minuteNow())
                Divider()
                SettingRow(title: "Warm from") {
                    DatePicker("Warm from", selection: time(\.warmFrom), displayedComponents: .hourAndMinute)
                        .labelsHidden()
                }
                Divider()
                SettingRow(title: "Back to neutral",
                           caption: model.settings.warmFrom == model.settings.warmTo
                               ? "Same as the start time, so warmth never comes on by schedule."
                               : nil) {
                    DatePicker("Back to neutral", selection: time(\.warmTo), displayedComponents: .hourAndMinute)
                        .labelsHidden()
                }
            }
        }
        SettingsGroup(title: "Presets") {
            let keys = model.settings.presetModifiers
            SettingRow(title: "\(keys.symbols)1–5 switch presets",
                       caption: model.settings.presetHotkeys
                           ? "From any app, in this order. If another app uses these keys, pick others."
                           : "Off, so other apps can use these keys.",
                       icon: "command") {
                toggle("Preset shortcuts",
                       Binding(get: { model.settings.presetHotkeys }, set: model.setPresetHotkeys))
            }
            Divider()
            ChoiceRow(title: "Shortcut keys",
                      options: PresetModifiers.allCases.map { ($0, "\($0.symbols)1–5") },
                      selection: Binding(get: { keys }, set: model.setPresetModifiers),
                      spoken: { "\($0.spoken) 1 to 5" })
                .disabled(!model.settings.presetHotkeys)
                .opacity(model.settings.presetHotkeys ? 1 : 0.5)
            Divider()
            HStack(alignment: .top, spacing: 6) {
                ForEach(Array(Warmth.presets.enumerated()), id: \.element.id) { index, preset in
                    Button { model.applyPreset(preset) } label: {
                        VStack(spacing: 4) {
                            Capsule()
                                .fill(WarmthControls.presetColor(index, preset,
                                                                 loss: Warmth.hueLoss(model.warmthNow)))
                                .frame(height: 6)
                            Text(preset.name).font(.caption).foregroundStyle(Color.primary.opacity(0.72))
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Apply \(preset.name) · \(Warmth.label(preset.level))")
                    .accessibilityLabel("Apply \(preset.name) warmth")
                }
            }
        }
    }

    // MARK: - More

    @ViewBuilder var more: some View {
        SettingsGroup(title: "Shortcuts and scripts") {
            SettingRow(title: "Allow luma:// links",
                       caption: "Lets Shortcuts, Raycast and scripts control Luma. Any app on this Mac can open these links, so it is off by default.",
                       icon: "link") {
                toggle("Allow luma:// links", setting(\.automationEnabled))
            }
            if model.settings.automationEnabled {
                ForEach(Self.commands, id: \.url) { command in
                    Divider()
                    SettingRow(title: command.title) {
                        Text(command.url).font(.caption.monospaced()).foregroundStyle(Color.primary.opacity(0.72))
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command.url, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(PillButtonStyle())
                        .accessibilityLabel("Copy \(command.title)")
                        .help("Copy \(command.url)")
                    }
                }
            }
        }
        SettingsGroup(title: "Help") {
            HStack(spacing: 8) {
                Button("Copy diagnostics", action: model.copyDiagnostics)
                Button("Report an issue") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/heymykro/luma/issues/new")!)
                }
            }
            .buttonStyle(PillButtonStyle())
        }
        SettingsGroup(title: "About") {
            SettingRow(title: "Luma \(model.versionDisplay)",
                       caption: Diagnostics.buildFlavor.map { "\($0) · local test build" }) {
                Button("Check for updates…") { Updater.checkNow() }
                    .buttonStyle(PillButtonStyle())
            }
            Divider()
            HStack(spacing: 8) {
                Button("What’s new") { NSWorkspace.shared.open(Updater.changelogPage) }
                Button("Website") { NSWorkspace.shared.open(URL(string: "https://getluma.app")!) }
                Spacer()
                Button("Quit Luma") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .buttonStyle(PillButtonStyle())
        }
    }

    private static func minuteNow() -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: Date())
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    private static let commands: [(title: String, url: String)] = [
        ("All displays to 40%", "luma://set?level=40"),
        ("Brighter", "luma://up"),
        ("Dimmer", "luma://down"),
        ("Warmth to 40%", "luma://warm?level=40"),
        ("Hard red", "luma://warm?level=100"),
        ("Pause or resume keys", "luma://pause"),
        ("Apply a preset", "luma://profile/Movie"),
    ]

    // MARK: - Pieces

    /// Under "Hold to change warmth": what the keys do, or why they don't.
    private var warmthKeysCaption: String {
        let s = model.settings
        guard let m = s.warmthModifier.modifier else { return "The brightness keys only change brightness." }
        guard m != s.flipModifier else {
            return "\(m.symbol) already adjusts the other way. Pick another key for warmth."
        }
        return "\(m.symbol) with brightness up warms the screen; with brightness down, cools it."
    }

    private func toggle(_ label: String, _ binding: Binding<Bool>) -> some View {
        // The switch style is set once, on the window's root view.
        Toggle(label, isOn: binding)
            .labelsHidden()
    }

    private func setting<Value>(_ keyPath: WritableKeyPath<Settings, Value>) -> Binding<Value> {
        Binding(get: { model.settings[keyPath: keyPath] }, set: { value in
            model.updateSettings { $0[keyPath: keyPath] = value }
        })
    }

    /// Minutes since midnight as a Date for DatePicker.
    private func time(_ keyPath: WritableKeyPath<Settings, Int>) -> Binding<Date> {
        Binding(get: {
            let m = model.settings[keyPath: keyPath]
            return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
        }, set: { date in
            let c = Calendar.current.dateComponents([.hour, .minute], from: date)
            var s = model.settings
            s[keyPath: keyPath] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            model.setWarmTimes(from: s.warmFrom, to: s.warmTo)
        })
    }
}
