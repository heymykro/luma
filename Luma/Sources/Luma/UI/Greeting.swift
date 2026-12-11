import SwiftUI

/// The hello when someone opens Luma by hand: the panel drops at its full size
/// with this greeting over it, which then lifts away as the rows rise in. The
/// panel's height never changes.
enum Greeting {
    struct Words: Equatable {
        let title: String
        let line: String
    }

    /// How long the greeting holds before it lifts away, from the panel opening.
    static let hold: TimeInterval = 2.6

    /// The words, by hour (0–23) and the account's full name.
    static func words(hour: Int, fullName: String) -> Words {
        let first = fullName.split(separator: " ").first.map(String.init) ?? ""
        let name = first.isEmpty || first.contains(where: \.isNumber) ? "" : ", \(first)"
        switch hour {
        case 5..<12: return Words(title: "Good morning\(name).", line: "Luma is here to help\nbrighten your day.")
        case 12..<17: return Words(title: "Good afternoon\(name).", line: "Luma is here to help\nbrighten your day.")
        case 17..<22: return Words(title: "Good evening\(name).", line: "Luma is here to keep your\nevening easy on the eyes.")
        default: return Words(title: "Hello\(name).", line: "Luma is here to keep your\nnight easy on the eyes.")
        }
    }

    static func now() -> Words {
        words(hour: Calendar.current.component(.hour, from: Date()), fullName: NSFullUserName())
    }
}

private func seg(_ t: Double, _ a: Double, _ b: Double) -> Double { min(1, max(0, (t - a) / (b - a))) }
private func easeOut(_ t: Double) -> Double { 1 - pow(1 - t, 3) }

/// The greeting over the panel: a sunrise, then the words. Every frame is a
/// function of the time since it appeared, so it plays the same each time.
struct GreetingCard: View {
    let words: Greeting.Words
    /// A fixed moment to draw, in seconds, for previews and checks.
    var frozenAt: TimeInterval?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let t = frozenAt ?? (reduceMotion ? 9 : context.date.timeIntervalSince(start))
            let title = easeOut(seg(t, 0.7, 1.2)), line = easeOut(seg(t, 0.85, 1.35))
            VStack(spacing: 12) {
                Sunrise(rise: easeOut(seg(t, 0.15, 1.05)), rays: easeOut(seg(t, 0.6, 1.6)),
                        glow: easeOut(seg(t, 0.35, 1.55)), breathe: sin(t * 2.2))
                    .frame(width: 140, height: 84)
                VStack(spacing: 6) {
                    Text(words.title)
                        .font(.system(size: 21, weight: .semibold))
                        .tracking(-0.3)
                        .opacity(title).offset(y: (1 - title) * 6)
                    Text(words.line)
                        .font(.system(size: 15))
                        .foregroundStyle(Color.primary.opacity(0.72))
                        .opacity(line).offset(y: (1 - line) * 6)
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 22)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(words.title) \(words.line.replacingOccurrences(of: "\n", with: " "))")
        .onAppear { start = Date() }
    }
}

/// Luma's mark drawn large: a horizon, a disc rising through it, and seven
/// rays that open one after another from the left, over a soft warm glow.
private struct Sunrise: View {
    let rise: Double, rays: Double, glow: Double, breathe: Double

    var body: some View {
        Canvas { ctx, size in
            let w = size.width, hy = size.height - 13, r: CGFloat = 20
            let cx = w / 2, inner = r + 5, outer = r + 17, line: CGFloat = 4.5
            let orange = Color.orange

            // the glow, behind everything
            let g = CGFloat(glow)
            let d = 150 * (0.4 + 0.6 * g)   // centred a little above the horizon, as the sun is
            let glowRect = CGRect(x: cx - d / 2, y: hy - 18 - d / 2, width: d, height: d)
            ctx.opacity = g * (0.85 + 0.15 * breathe)
            ctx.fill(Path(ellipseIn: glowRect), with: .radialGradient(
                Gradient(stops: [.init(color: orange.opacity(0.5), location: 0),
                                 .init(color: orange.opacity(0.16), location: 0.38),
                                 .init(color: .clear, location: 0.7)]),
                center: CGPoint(x: glowRect.midX, y: glowRect.midY), startRadius: 0, endRadius: glowRect.width / 2))
            ctx.opacity = 1

            // the disc, seen only above the horizon
            ctx.drawLayer { layer in
                layer.clip(to: Path(CGRect(x: 0, y: 0, width: w, height: hy)))
                let y = hy + r * 1.15 * (1 - CGFloat(rise))
                layer.fill(Path(ellipseIn: CGRect(x: cx - r, y: y - r, width: r * 2, height: r * 2)), with: .color(orange))
            }

            // the rays, left to right
            for i in 0..<7 {
                let k = min(1, max(0, rays * 7 - Double(i)))
                guard k > 0 else { continue }
                let e = CGFloat(easeOut(k)), a = Double.pi - Double(i) * Double.pi / 6
                let o = inner + (outer - inner) * e
                var p = Path()
                p.move(to: CGPoint(x: cx + cos(a) * inner, y: hy - sin(a) * inner))
                p.addLine(to: CGPoint(x: cx + cos(a) * o, y: hy - sin(a) * o))
                ctx.opacity = 0.35 + 0.65 * e
                ctx.stroke(p, with: .color(orange), style: StrokeStyle(lineWidth: line, lineCap: .round))
            }
            ctx.opacity = 1

            // the horizon, widening as the sun comes up
            let half = 58 * (0.6 + 0.4 * min(1, CGFloat(rise) * 1.5))
            var h = Path()
            h.move(to: CGPoint(x: cx - half, y: hy))
            h.addLine(to: CGPoint(x: cx + half, y: hy))
            ctx.stroke(h, with: .color(orange), style: StrokeStyle(lineWidth: line, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

/// How the greeting leaves: it lifts, softens and fades.
struct LiftAway: ViewModifier {
    let k: CGFloat
    func body(content: Content) -> some View {
        content.opacity(1 - k).offset(y: -28 * k).blur(radius: 4 * k)
    }
}

/// A row of the panel: hidden under the greeting, then rising into place, one
/// after another, as the greeting lifts. Any other time it is simply there.
struct RiseIn: ViewModifier {
    let order: Int
    let hidden: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(hidden ? 0 : 1)
            .offset(y: hidden && !reduceMotion ? 10 : 0)
            .animation(hidden ? nil : .spring(response: 0.5, dampingFraction: 0.85)
                .delay(0.1 + 0.07 * Double(order)), value: hidden)
    }
}
