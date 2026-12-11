import AppKit
import SwiftUI

/// Shared pieces of Luma's look, used by the panel and by Settings.

private struct LumaAccentKey: EnvironmentKey {
    static let defaultValue = Color.orange
}

private struct LumaHueLossKey: EnvironmentKey {
    static let defaultValue = 0.0
}

extension EnvironmentValues {
    /// How much hue the warmed screen has lost (see `Warmth.hueLoss`); Luma's
    /// coloured pieces dim themselves by it so they stay distinguishable.
    var lumaHueLoss: Double {
        get { self[LumaHueLossKey.self] }
        set { self[LumaHueLossKey.self] = newValue }
    }

    /// The warm colour Luma tints its own chrome with: the warmth setting's
    /// colour while warmth is on, the brand orange otherwise.
    var lumaAccent: Color {
        get { self[LumaAccentKey.self] }
        set { self[LumaAccentKey.self] = newValue }
    }
}

extension View {
    /// Keeps Luma's own interface readable on a screen it has turned red.
    /// A warmed screen shows less and less green and blue, and at hard red
    /// none: an orange switch and its white knob, or four of the five preset
    /// bars, become the same red. This tells Luma's coloured pieces how much
    /// hue is gone, and each dims itself to match (`Warmth.RGB.readable`), so
    /// a difference in colour becomes a difference in brightness, which the
    /// red channel still carries. Not a filter: a grey conversion would turn
    /// pure red, the brightest thing such a screen can show, nearly black.
    func readableWhenWarm(_ level: Float) -> some View {
        environment(\.lumaHueLoss, Warmth.hueLoss(level))
    }

    /// Supporting text on a glass surface. The system's secondary colour is
    /// tuned for opaque windows and goes thin over glass, and 10 pt captions
    /// were hard to read there, so supporting text is the label colour at a
    /// fixed strength, one size up.
    func lumaCaption() -> some View {
        font(.subheadline).foregroundStyle(Color.primary.opacity(0.72))
    }

    /// For a scroll view that normally fits its content: no rubber-banding
    /// when there is nothing to scroll.
    @ViewBuilder func bouncesOnlyWhenScrollable() -> some View {
        if #available(macOS 13.3, *) {
            scrollBounceBehavior(.basedOnSize)
        } else {
            self
        }
    }

    /// The rounded group both surfaces are built from. Not glass itself (it
    /// sits on a glass surface, and glass on glass turns to mud) but cut like
    /// it: a faint fill with a lit top edge.
    func lumaCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return padding(12)
            .background(Color.primary.opacity(0.055), in: shape)
            .overlay(shape.strokeBorder(Self.glassEdge, lineWidth: 0.75))
    }

    /// The highlight along the top of a glass-cut shape, fading down its sides.
    static var glassEdge: LinearGradient {
        LinearGradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.03)],
                       startPoint: .top, endPoint: .bottom)
    }

    /// Real Liquid Glass behind a small control where the system has it
    /// (macOS 26), tinted and reacting to the pointer; a flat fill elsewhere,
    /// and whenever Reduce Transparency is on.
    ///
    /// Glass over a dark window comes out darker than the card it sits on, and
    /// loses its tint when the window is not key. `wash` lays a little white
    /// over it so a control or a chosen segment stays the lighter element in
    /// every window state.
    func lumaGlass<S: InsettableShape>(in shape: S, tint: Color? = nil, flat: Color,
                                       wash: Double = 0) -> some View {
        modifier(LumaGlass(shape: shape, tint: tint, flat: flat, wash: wash))
    }
}

private struct LumaGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let flat: Color
    let wash: Double
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *), !reduceTransparency {
            content
                .background(Color.white.opacity(wash), in: shape)
                .glassEffect(.regular.tint(tint).interactive(), in: shape)
        } else {
            content
                .background(flat, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5))
        }
    }
}

/// The surface of a whole window: Liquid Glass on macOS 26, the system's
/// translucent window material before it. The window itself must be
/// non-opaque with a clear background for either to show what is behind it.
struct WindowGlass: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
        } else {
            // A thin wash of the window colour over the glass: enough to keep
            // text steady over a bright or busy desktop, not enough to hide
            // that it is glass.
            ZStack {
                if #available(macOS 26.0, *) {
                    Color.clear.glassEffect(.regular, in: Rectangle())
                } else {
                    LegacyWindowMaterial()
                }
                Color(nsColor: .windowBackgroundColor).opacity(0.3)
            }
        }
    }
}

private struct LegacyWindowMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The mark in the panel and Settings headers. It is the menu-bar icon's own
/// image, frame for frame: rays grow and shrink with brightness, the sun
/// sets to a moon at zero, and both places always agree. Held in its own
/// small object so that an animating icon redraws this one view, not the
/// whole panel.
final class LiveLogo: ObservableObject {
    @Published var image = TrayIcon.image(brightness: 1, paused: false)
}

struct LiveLogoView: View {
    @ObservedObject var logo: LiveLogo

    var body: some View {
        Image(nsImage: logo.image)
            .renderingMode(.template)
            .foregroundStyle(.orange)
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
    }
}

/// A round icon button, like Control Center's: a glyph on a quiet disc that
/// brightens under the pointer and when pressed.
struct CircleIconButtonStyle: ButtonStyle {
    var diameter: CGFloat = 26

    func makeBody(configuration: Configuration) -> some View {
        Disc(pressed: configuration.isPressed, diameter: diameter) { configuration.label }
    }

    private struct Disc<Label: View>: View {
        let pressed: Bool
        let diameter: CGFloat
        @ViewBuilder let label: () -> Label
        @State private var hovering = false

        var body: some View {
            label()
                .font(.system(size: diameter / 2, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
                .frame(width: diameter, height: diameter)
                .lumaGlass(in: Circle(), flat: Color.primary.opacity(pressed ? 0.22 : hovering ? 0.16 : 0.1))
                .contentShape(Circle())
                .onHover { hovering = $0 }
        }
    }
}

/// A short row of mutually exclusive choices, drawn as one capsule with the
/// chosen segment raised: the panel's idiom for "pick one of a few".
struct ChoiceChips<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var label = ""
    /// An SF Symbol per option, for the page tabs.
    var icon: ((Value) -> String)?
    /// Tint the chosen segment in Luma's accent instead of a neutral grey.
    var tinted = false
    /// What VoiceOver says for an option, when its title is symbols.
    var spoken: ((Value) -> String)?
    @Environment(\.lumaAccent) private var accent
    @Environment(\.lumaHueLoss) private var hueLoss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let on = option.value == selection
                Button {
                    // The highlight slides to the new choice rather than jumping.
                    withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.86)) {
                        selection = option.value
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let icon {
                            Image(systemName: icon(option.value)).font(.caption)
                                .accessibilityHidden(true)
                        }
                        Text(option.title)
                            .font(.callout.weight(on ? .medium : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(Color.primary.opacity(on ? 1 : 0.8))
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity, minHeight: icon == nil ? 22 : 24)
                    .background {
                        if on {
                            // A tint is a weak signal once the screen cannot
                            // show hue, so it grows stronger as hue is lost.
                            // The chosen segment is a bead of glass that
                            // slides along the trough.
                            Color.clear
                                .lumaGlass(in: Capsule(),
                                           tint: tinted ? accent.opacity(0.3 + 0.25 * hueLoss) : nil,
                                           flat: tinted ? accent.opacity(0.3 + 0.25 * hueLoss)
                                                        : Color.primary.opacity(0.14),
                                           wash: tinted ? 0.1 : 0.16)
                                .matchedGeometryEffect(id: "choice", in: highlight)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
                .accessibilityLabel(spoken?(option.value) ?? option.title)
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.055), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.06), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// A quiet capsule button for secondary actions inside a card.
struct PillButtonStyle: ButtonStyle {
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout)
            .foregroundStyle(destructive ? Color.red : Color.primary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(minHeight: 22)
            .lumaGlass(in: Capsule(), flat: Color.primary.opacity(configuration.isPressed ? 0.2 : 0.1),
                       wash: configuration.isPressed ? 0.16 : 0.08)
            .contentShape(Capsule())
    }
}

/// One setting: what it is on the left (with an optional line of explanation
/// under it), its control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    var caption: String?
    var icon: String?
    @ViewBuilder let control: () -> Control
    @Environment(\.lumaAccent) private var accent

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if let icon {
                Image(systemName: icon).font(.callout).foregroundStyle(accent)
                    .frame(width: 20).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).lineLimit(1)
                if let caption {
                    Text(caption).lumaCaption()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control()
        }
        .frame(minHeight: 24)
    }
}

extension View {
    /// A soft accent ring around a row, to show where a setting is. It breathes
    /// twice, then fades when `on` goes false. Reduce Motion: a steady ring.
    func spotlight(_ on: Bool) -> some View { modifier(Spotlight(on: on)) }
}

private struct Spotlight: ViewModifier {
    let on: Bool
    @Environment(\.lumaAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathe = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .background(shape.fill(accent.opacity(on ? 0.12 : 0)).padding(-6))
            .overlay(shape.strokeBorder(accent.opacity(on ? (breathe ? 0.95 : 0.55) : 0), lineWidth: 1.5)
                .shadow(color: accent.opacity(on ? (breathe ? 0.7 : 0.3) : 0), radius: breathe ? 10 : 5)
                .padding(-6))
            .animation(.easeOut(duration: 0.4), value: on)
            .onChange(of: on) { now in
                guard now, !reduceMotion else { breathe = false; return }
                withAnimation(.easeInOut(duration: 0.6).repeatCount(4, autoreverses: true)) { breathe = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { breathe = false }
            }
    }
}

/// A setting whose choices need the full width: title above, chips below.
struct ChoiceRow<Value: Hashable>: View {
    let title: String
    var caption: String?
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var spoken: ((Value) -> String)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.body)
            ChoiceChips(options: options, selection: $selection, label: title, spoken: spoken)
            if let caption {
                Text(caption).lumaCaption()
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A titled card of rows, hairlines between them.
struct SettingsGroup<Content: View>: View {
    var title: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title).font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary.opacity(0.78))
                    .padding(.horizontal, 12)
            }
            VStack(alignment: .leading, spacing: 10) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .lumaCard()
        }
    }
}

/// A little screen you click on to place the brightness indicator.
struct IndicatorPicker: View {
    @Binding var position: HUDPosition
    @Environment(\.lumaAccent) private var accent

    private static let spots: [(HUDPosition, String, Alignment, CGSize)] = [
        (.top, "Top", .top, CGSize(width: 34, height: 7)),
        (.topRight, "Top right", .topTrailing, CGSize(width: 22, height: 7)),
        (.left, "Left", .leading, CGSize(width: 7, height: 24)),
        (.right, "Right", .trailing, CGSize(width: 7, height: 24)),
    ]

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.08))
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
                ForEach(Self.spots, id: \.0) { spot in
                    let on = spot.0 == position
                    Button { position = spot.0 } label: {
                        Capsule()
                            .fill(on ? accent : Color.primary.opacity(0.38))
                            .shadow(color: on ? accent.opacity(0.6) : .clear, radius: 4)
                            .frame(width: spot.3.width, height: spot.3.height)
                            // The pill is small; the corner of the screen is the target.
                            .frame(width: max(44, spot.3.width + 16), height: max(30, spot.3.height + 12))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: spot.2)
                    .accessibilityLabel(spot.1)
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .help(spot.1)
                }
            }
            .frame(width: 132, height: 82)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Indicator position")
            VStack(alignment: .leading, spacing: 3) {
                Text("Indicator").font(.body)
                Text(Self.spots.first { $0.0 == position }?.1 ?? "")
                    .font(.callout.weight(.medium)).foregroundStyle(accent)
                Text("Click a spot on the screen to move it.")
                    .lumaCaption()
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

/// The day as a bar, warm where the schedule has warmth on, using the same
/// fade the engine applies. A dot marks now.
struct DayTimeline: View {
    /// Warm window in minutes since midnight; nil = always on.
    let window: (from: Int, to: Int)?
    var now: Int?
    @Environment(\.lumaAccent) private var accent

    private func strength(_ minute: Int) -> Double {
        guard let window else { return 1 }
        return Double(Warmth.scheduleRamp(minute: minute, from: window.from, to: window.to))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    LinearGradient(stops: stride(from: 0, through: 1440, by: 10).map {
                        .init(color: accent.opacity(strength($0 % 1440)), location: CGFloat($0) / 1440)
                    }, startPoint: .leading, endPoint: .trailing)
                    if let now {
                        Circle().fill(.white)
                            .shadow(color: .black.opacity(0.3), radius: 1)
                            .frame(width: 8, height: 8)
                            .offset(x: geo.size.width * CGFloat(now) / 1440 - 4)
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 12)
            HStack {
                Text("00:00")
                Spacer()
                if let window, window.from == window.to {
                    Text("Never warm")
                } else if let window {
                    Text("Warm \(Self.clock(window.from)) to \(Self.clock(window.to))")
                } else {
                    Text("Warm all day")
                }
                Spacer()
                Text("24:00")
            }
            .font(.caption).monospacedDigit().foregroundStyle(Color.primary.opacity(0.72))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(window.map { $0.from == $0.to ? "Never warm" : "Warm from \(Self.clock($0.from)) to \(Self.clock($0.to))" } ?? "Warm all day")
    }

    static func clock(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }
}
