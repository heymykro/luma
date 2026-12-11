import AppKit
import SwiftUI

/// The panel: brightness, then warmth with its presets, on one surface. NSPopover owns the material and
/// chrome. Nothing here appears or collapses while it is open.
struct PopoverView: View {
    static let width: CGFloat = 292

    @ObservedObject var model: AppModel
    let openSettings: () -> Void
    let close: () -> Void
    /// Height the content wants, to know whether it has to scroll.
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        // Opened by hand, the panel drops at its full size with a greeting over
        // it; the greeting lifts away and the rows rise in. The height never changes.
        panel.overlay {
            if let greeting = model.greeting {
                GreetingCard(words: greeting)
                    .transition(.modifier(active: LiftAway(k: 1), identity: LiftAway(k: 0)))
            }
        }
    }

    private var panel: some View {
        // The panel is sized to its content, so normally there is no bar: one
        // that comes and goes would take its width out of the sliders. Only
        // when the content is taller than the screen allows does it scroll,
        // and then the bar shows.
        ScrollView(showsIndicators: contentHeight > model.panelMaxHeight + 0.5) {
            VStack(alignment: .leading, spacing: 16) {
                // The header is a caption for what is under it, so it sits
                // closer to the first card than the sections sit to each other.
                PanelHeader(model: model, openSettings: openSettings, close: close)
                    .padding(.bottom, -8)
                    .modifier(RiseIn(order: 0, hidden: model.greeting != nil))

                Group {
                    if !model.axTrusted {
                        notice("Enable brightness keys",
                               "Allow Accessibility access to use your keyboard. Sliders work without it.") {
                            Button("Grant Access…") {
                                if !Accessibility.prompt() { Accessibility.openSystemSettings() }
                            }
                        }
                    } else if !model.settings.hasOnboarded {
                        // Dismissing closes the panel; the flag is committed once
                        // it is off screen, so the height never changes under the
                        // pointer.
                        notice("Brightness and warmth for every display.",
                               "Drag a slider or use your brightness keys. Schedules and display health are in Settings.") {
                            Button("Got it", action: close)
                        }
                    }
                }
                .modifier(RiseIn(order: 1, hidden: model.greeting != nil))

                // Brightness first: it is what the panel is opened for, and
                // the row that speaks for every display or any one of them.
                BrightnessControls(model: model, openSettings: openSettings)
                    .modifier(RiseIn(order: 1, hidden: model.greeting != nil))

                // Warmth last, with its presets directly beneath it.
                VStack(alignment: .leading, spacing: 8) {
                    WarmthControls(model: model)
                    PresetBars(model: model)
                }
                .modifier(RiseIn(order: 2, hidden: model.greeting != nil))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { contentHeight = geo.size.height }
                    .onChange(of: geo.size.height) { contentHeight = $0 }
            })
        }
        .bouncesOnlyWhenScrollable()
        .controlSize(.small)
        // The width of a Control Center module (its Display slider), so the
        // panel sits beside the system's own without looking narrower.
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: model.panelMaxHeight)
        .background(alignment: .bottom) { WarmthGlow(model: model) }
        .readableWhenWarm(model.warmthNow)
    }

    private func notice<Actions: View>(_ title: String, _ body: String,
                                       @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(body).font(.caption).foregroundStyle(Color.primary.opacity(0.72))
            actions()
        }
    }
}

/// A soft light rising from the bottom middle of the panel in the colour
/// warmth is set to, so the panel itself hints at what the screen is doing.
/// Nothing when warmth is off.
struct WarmthGlow: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let s = model.settings
        let on = s.warmthOn && !reduceTransparency
        let strength = colorScheme == .dark ? 0.34 : 0.26
        EllipticalGradient(
            colors: [WarmthControls.swatch(s.warmth).opacity(on ? strength : 0), .clear],
            center: .bottom, startRadiusFraction: 0, endRadiusFraction: 0.72
        )
        .frame(height: 170)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(.easeOut(duration: 0.25), value: on)
    }
}

/// Brightness, grouped in one card: a master row that drives every display,
/// then a row per display. Each row is a line (icon, name, level) over a
/// full-width slider, so the handle never sits on a label. With a single
/// display there is just its row.
struct BrightnessControls: View {
    @ObservedObject var model: AppModel
    let openSettings: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Dark to light along the track, in a plain neutral: the bar itself
    /// brightens as the level rises. It does not follow warmth.
    private var fill: [Color] {
        // On a light panel a pure white end would vanish into the track.
        let top = colorScheme == .dark ? 1.0 : 0.84
        return [Color(white: 0.3), Color(white: 0.6), Color(white: top)]
    }

    var body: some View {
        let displays = model.active
        // One structure for any number of displays, so a display plugged in or
        // out while the panel is open fades its row in or out, and the rows
        // already there keep their place instead of the whole card redrawing.
        VStack(alignment: .leading, spacing: 12) {
            if displays.isEmpty {
                // Still scanning, or every display is excluded or unsupported.
                emptyRow
            }
            if displays.count > 1 {
                master.transition(.opacity)
                Divider().transition(.opacity)
            }
            ForEach(displays) {
                row($0).transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: displays.map(\.id))
        .lumaCard()
        // The card reaches a little past the content edge, as system groups do.
        .padding(.horizontal, -6)
    }

    private var master: some View {
        let text = model.allMixed ? "Mixed" : percent(model.allValue)
        return VStack(alignment: .leading, spacing: 6) {
            ControlTitle(value: text) {
                title("All Displays", icon: "square.grid.2x2", tint: .secondary).fontWeight(.medium)
            }
            GradientSlider(value: model.allValue, fill: fill, label: "All displays brightness",
                           valueText: text, hitSlop: (6, 6), glow: true,
                           onChange: model.setAllBrightness)
        }
        .help(model.allMixed ? "Drag to set every display to the same brightness" : "")
    }

    private func row(_ display: DisplayInfo) -> some View {
        let text = display.writeFailed ? "Couldn’t set" : percent(display.brightness)
        return VStack(alignment: .leading, spacing: 6) {
            ControlTitle(value: text) {
                title(display.name, icon: display.builtin ? "laptopcomputer" : "display", tint: .secondary)
                    .help(display.name)
            }
            GradientSlider(value: display.brightness, fill: fill,
                           label: "\(display.name) brightness", valueText: text,
                           hitSlop: (6, 6), glow: true) { v in
                model.setBrightness(id: display.id, value: v)
            }
        }
        .help(!display.writeFailed ? ""
              : display.builtin ? "Couldn’t change brightness."
              : "Couldn’t change brightness. Try reconnecting the display.")
    }

    private var emptyRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            ControlTitle(value: "") {
                if model.displays.isEmpty {
                    title("Looking for displays…", icon: "display", tint: .secondary)
                        .foregroundStyle(Color.primary.opacity(0.72))
                } else {
                    Button {
                        model.requestedSettingsPage = "displays"
                        openSettings()
                    } label: {
                        title("No controllable displays", icon: "display", tint: .secondary)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.primary.opacity(0.72))
                    .help("Open Settings to choose which displays Luma controls")
                }
            }
            GradientSlider(value: 0, fill: fill, label: "Brightness", valueText: "") { _ in }
                .disabled(true)
                .opacity(0.4)
        }
    }

    private func title(_ name: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(tint)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(name).lineLimit(1).truncationMode(.tail)
        }
    }

    private func percent(_ value: Float) -> String { "\(Int((value * 100).rounded()))%" }
}

/// The panel's top row, at a fixed height: the brand and version on the left,
/// the settings button on the right. A pause, and an update when there is
/// one, show in slots on this row rather than as rows that would resize the
/// panel.
struct PanelHeader: View {
    @ObservedObject var model: AppModel
    let openSettings: () -> Void
    let close: () -> Void
    /// Written by the updater; SwiftUI watches the default, so the button
    /// appears without the panel having to ask.
    @AppStorage(Updater.availableKey) private var availableUpdate = ""
    @Environment(\.lumaAccent) private var accent

    var body: some View {
        let update = Updater.pending(availableUpdate)
        HStack(spacing: 6) {
            // The brand mark, live: the same image the menu bar is showing.
            LiveLogoView(logo: model.logo)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("Luma").font(.headline)
                // The row is too narrow for the version and the pause link.
                if !model.paused {
                    // Faint on purpose: there to be found, not read every time.
                    Text(model.versionDisplay)
                        .font(.caption).foregroundStyle(Color.primary.opacity(0.45))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if model.paused {
                Button("Keys paused · Resume") { model.setPaused(false) }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Keyboard and scroll control is paused. Click to resume.")
            }
            if let update {
                // The alert it opens is modal, so the panel goes first.
                Button { close(); Updater.checkNow() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(accent)
                        // Beside the pause link there is room for the glyph only.
                        if !model.paused { Text("Update") }
                    }
                }
                .buttonStyle(PillButtonStyle())
                .accessibilityLabel("Update to Luma \(update)")
                .help("Luma \(update) is available")
            }
            Button(action: openSettings) { Image(systemName: "gearshape") }
                .buttonStyle(CircleIconButtonStyle())
                // A little more reach than the disc, into the panel's margins.
                .padding(.vertical, 5).padding(.trailing, 5)
                .contentShape(Rectangle())
                .padding(.vertical, -5).padding(.trailing, -5)
                .keyboardShortcut(",")
                .accessibilityLabel("Settings")
                .help("Settings")
        }
        .frame(height: 26)
    }
}
