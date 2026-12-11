import SwiftUI

/// Title, value, switch, slider. The switch turns warmth off and back on at
/// the same level; dragging to the left end also turns it off. The thumb
/// catches on the presets as it passes; the presets themselves are the bars
/// at the foot of the panel (`PresetBars`). Fixed height in every state.
struct WarmthControls: View {
    @ObservedObject var model: AppModel
    @Environment(\.lumaHueLoss) private var hueLoss

    var body: some View {
        let s = model.settings
        let scheduled = s.warmthOn && s.warmthSchedule != .always
        // On, but the schedule is in its day phase: nothing is on screen yet.
        let waiting = scheduled && model.warmthNow < 0.001
        let text = !s.warmthOn ? "Off" : waiting ? model.warmStartText : Warmth.label(s.warmth)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                ControlTitle(value: text, scheduled: scheduled) { Text("Warmth") }
                // Off and back on at the same level, without touching the slider.
                Toggle("Warmth", isOn: Binding(get: { s.warmthOn }, set: model.setWarmthOn))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    // In Luma's own warm colour, not the system accent: a blue
                    // "on" would read as off once the screen is red.
                    .tint(Self.swatch(max(s.warmth, Warmth.level(kelvin: 3400)), loss: hueLoss))
                    .help(s.warmthOn ? "Turn warmth off" : "Turn warmth on")
            }
            // The handle stays at the remembered level while off, dimmed, so
            // the switch shows what it will bring back.
            GradientSlider(value: s.warmth, fill: Self.spectrum(loss: hueLoss),
                           label: "Warmth", valueText: text,
                           snapPoints: Warmth.presets.map(\.level),
                           hitSlop: (3, 4), glow: s.warmthOn) { v in
                if v < 0.005 { model.setWarmthOn(false) } else { model.setWarmthLevel(v) }
            }
            .opacity(s.warmthOn ? 1 : 0.6)
        }
    }

    /// The cool end of the track: the blue light warmth takes away.
    private static let cool = Warmth.RGB(r: 0.42, g: 0.68, b: 1.0)

    /// Blue light on the left, none of it on the right. `loss` dims it for a
    /// screen that can no longer show the hues (see `Warmth.RGB.readable`).
    static func spectrum(loss: Double = 0) -> [Color] {
        let warm = stride(from: Float(0.12), through: 1, by: 0.11).map { swatch($0, loss: loss) }
        return [color(cool.readable(loss: loss)), swatch(0.04, loss: loss)] + warm + [swatch(1, loss: loss)]
    }

    static func swatch(_ level: Float, loss: Double = 0) -> Color {
        color(Warmth.rgb(level).readable(loss: loss))
    }

    /// A preset's bar colour; Neutral is drawn in the cool blue.
    static func presetColor(_ index: Int, _ preset: Warmth.Preset, loss: Double) -> Color {
        index == 0 ? color(cool.readable(loss: loss)) : swatch(preset.level, loss: loss)
    }

    private static func color(_ c: Warmth.RGB) -> Color {
        Color(red: Double(c.r), green: Double(c.g), blue: Double(c.b))
    }
}

/// The warmth presets as five slim bars in their own colours: tap one to
/// jump there. The slider also catches on the same five positions.
struct PresetBars: View {
    @ObservedObject var model: AppModel
    @Environment(\.lumaHueLoss) private var hueLoss

    var body: some View {
        let s = model.settings
        // On, but the schedule is in its day phase: nothing is selected yet.
        let waiting = s.warmthOn && s.warmthSchedule != .always && model.warmthNow < 0.001
        let selected = waiting ? nil : model.selectedPreset
        HStack(spacing: 6) {
            ForEach(Array(Warmth.presets.enumerated()), id: \.element.id) { index, preset in
                let on = selected == preset.name
                Button { model.applyPreset(preset) } label: {
                    Capsule()
                        .fill(WarmthControls.presetColor(index, preset, loss: hueLoss))
                        // On a reddened screen the bars' colours sit close
                        // together, so the chosen one goes to white, the
                        // brightest thing that screen can show.
                        .overlay(Capsule().fill(Color.white.opacity(on ? hueLoss : 0)))
                        .frame(height: on ? 8 : 6)
                        .opacity(on ? 1 : 0.75)
                        // The bar is thin; the target is the 20 pt strip
                        // plus the gaps around it, so neighbours meet edge
                        // to edge.
                        .frame(height: 20)
                        .padding(.top, 4).padding(.bottom, 8).padding(.horizontal, 3)
                        .contentShape(Rectangle())
                        .padding(.top, -4).padding(.bottom, -8).padding(.horizontal, -3)
                }
                .buttonStyle(.plain)
                .help(s.presetHotkeys ? "\(preset.name) · \(s.presetModifiers.symbols)\(index + 1)" : preset.name)
                .accessibilityLabel("\(preset.name) warmth")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .frame(height: 20)
    }
}

/// One line above a slider: what it is on the left, where it is on the right.
/// The only label a control gets.
struct ControlTitle<Title: View>: View {
    let value: String
    var scheduled = false
    @ViewBuilder let title: () -> Title

    var body: some View {
        HStack(spacing: 5) {
            title().font(.body)
            Spacer(minLength: 8)
            if scheduled {
                Image(systemName: "clock").font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .help("Following your warmth schedule")
            }
            Text(value).font(.body).monospacedDigit().foregroundStyle(Color.primary.opacity(0.72))
                .lineLimit(1).layoutPriority(1)
        }
        .frame(height: 16)
    }
}

/// A slider whose filled part is a gradient, drawn rather than tinted, so the
/// warmth track can run blue to red. Click the track to jump, drag to scrub,
/// arrow keys when focused.
struct GradientSlider: View {
    let value: Float
    let fill: [Color]
    let label: String
    let valueText: String
    /// Values the thumb catches on while dragging. Anywhere between them is
    /// still reachable; hold ⌥ to drag straight through.
    var snapPoints: [Float] = []
    /// Extra reach above and below the visible control, taken from the gaps
    /// around it, so the target is comfortable for a trackpad or a finger
    /// without the control or the panel growing.
    var hitSlop: (top: CGFloat, bottom: CGFloat) = (0, 0)
    /// A halo in the fill's own colours that grows along the track: none at
    /// the left end, strongest at the right.
    var glow = false
    let onChange: (Float) -> Void

    /// How close, in points of track, the thumb must come to a snap point.
    private static let snapReach: CGFloat = 5
    @State private var heldSnap: Float?

    /// `value`, or the nearest of `points` if one lies within `reach`.
    static func snapped(_ value: Float, to points: [Float], reach: Float) -> Float {
        guard let nearest = points.min(by: { abs($0 - value) < abs($1 - value) }),
              abs(nearest - value) <= reach else { return value }
        return nearest
    }

    /// The handle is the current macOS capsule: wider than it is tall.
    static let thumb: CGFloat = 24
    private static let thumbHeight: CGFloat = 16
    private static let track: CGFloat = 6
    /// Where inside the thumb the pointer took hold; nil between drags.
    @State private var grab: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let usable = max(1, geo.size.width - Self.thumb)
            let x = usable * CGFloat(min(1, max(0, value)))
            ZStack(alignment: .leading) {
                // The track runs the full width, so its ends line up with the
                // title and value above it; the handle travels inside it.
                Capsule().fill(.quaternary)
                    .frame(height: Self.track)
                // The full gradient, revealed up to just under the handle with a
                // round end, so a colour always sits at the same place on the
                // track and a see-through (switched off) handle shows no cut.
                let filled = Capsule()
                    .fill(LinearGradient(colors: fill, startPoint: .leading, endPoint: .trailing))
                    .frame(height: Self.track)
                    .mask(alignment: .leading) {
                        Capsule().frame(width: x + Self.track)
                    }
                if glow {
                    // A blurred copy of the filled part, faded in from left to
                    // right across the whole track: a low level barely glows,
                    // a high one glows most at its bright end.
                    filled
                        .blur(radius: 5)
                        .mask(LinearGradient(colors: [.clear, .white],
                                             startPoint: .leading, endPoint: .trailing)
                            .padding(.vertical, -12))
                        .allowsHitTesting(false)
                }
                filled
                SliderHandle(pressed: grab != nil)
                    .frame(width: Self.thumb, height: Self.thumbHeight)
                    .offset(x: x)
            }
            .frame(maxHeight: .infinity)
            .padding(.top, hitSlop.top).padding(.bottom, hitSlop.bottom)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let fromCentre = g.startLocation.x - (x + Self.thumb / 2)
                    let onThumb = grab != nil || abs(fromCentre) <= Self.thumb / 2
                    let offset = grab ?? (abs(fromCentre) <= Self.thumb / 2 ? fromCentre : 0)
                    if grab == nil {
                        grab = offset
                        // A press on the thumb is a grab, not a jump: nothing
                        // changes until the pointer moves.
                        if onThumb { return }
                    }
                    let raw = Float(min(1, max(0, (g.location.x - offset - Self.thumb / 2) / usable)))
                    let free = snapPoints.isEmpty || NSEvent.modifierFlags.contains(.option)
                    let next = free ? raw
                        : Self.snapped(raw, to: snapPoints, reach: Float(Self.snapReach / usable))
                    // One tick on the trackpad as the thumb catches.
                    let snap: Float? = next != raw ? next : nil
                    if let snap, snap != heldSnap {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                    heldSnap = snap
                    onChange(next)
                }
                .onEnded { _ in grab = nil; heldSnap = nil })
            .padding(.top, -hitSlop.top).padding(.bottom, -hitSlop.bottom)
        }
        .frame(height: Self.thumbHeight + 5)
        .modifier(KeyboardFocusable())
        .onMoveCommand { direction in
            switch direction {
            case .right, .up: onChange(min(1, value + 0.05))
            case .left, .down: onChange(max(0, value - 0.05))
            @unknown default: break
            }
        }
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(valueText)
        .accessibilityAdjustableAction { direction in
            let step: Float = direction == .increment ? 0.05 : -0.05
            onChange(min(1, max(0, value + step)))
        }
    }
}

/// The slider handle as macOS 26 draws it: a white capsule at rest that
/// swells a little and turns to clear Liquid Glass while it is held, so the
/// track shows through it. Before macOS 26 it stays a white capsule.
private struct SliderHandle: View {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.lumaHueLoss) private var hueLoss

    var body: some View {
        Group {
            if #available(macOS 26.0, *), pressed {
                // Held, the handle turns to clear glass, like the system's own
                // sliders: a lens over the track with a bright rim. Regular
                // glass over this dark panel read as a dark blob.
                Capsule().fill(Color.white.opacity(0.22))
                    .glassEffect(.clear.interactive(), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.6), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
            } else {
                Capsule().fill(.white)
                    .shadow(color: .black.opacity(0.2), radius: 1.5, y: 0.5)
                    // A firmer edge as the screen reddens, where a white
                    // handle on a bright fill would otherwise melt into it.
                    .overlay(Capsule().strokeBorder(Color.black.opacity(0.06 + 0.3 * hueLoss),
                                                    lineWidth: 0.5 + hueLoss))
            }
        }
        .scaleEffect(pressed ? CGSize(width: 1.25, height: 1.35) : CGSize(width: 1, height: 1))
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.75), value: pressed)
    }
}

/// Keyboard-navigation users can reach the slider; everyone else never sees
/// a focus ring on it.
private struct KeyboardFocusable: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14, *) {
            content.focusable(interactions: .activate)
        } else {
            content.focusable()
        }
    }
}
