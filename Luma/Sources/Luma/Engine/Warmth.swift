import Foundation

/// Screen warmth as a per-channel multiplier on the gamma table, from neutral
/// down to hard red (green and blue fully off).
///
/// Night Shift used to drive this, but it stops near 2700K and applies one
/// value to every display. Luma already owns the gamma table for sub-zero
/// dimming, so warmth now rides in the same write: table = base × dim × tint.
/// One owner, one write, so the two compose instead of fighting.
///
/// The slider is a single 0...1 `level`, in three stretches:
///   0 ... gentleEnd          6500K → 2700K: the everyday range, and all of
///                            what Night Shift offers, given two thirds of
///                            the travel
///   gentleEnd ... redStart   2700K → 1000K: deeper than Night Shift goes
///   redStart ... 1           1000K's orange-red blends into pure red (1, 0, 0)
/// Each Kelvin stretch is linear in mireds (equal perceived steps). One
/// straight run from 6500K to 1000K put Night Shift's warmest setting at 23%
/// of the slider, so the screen looked red almost as soon as it moved.
enum Warmth {
    struct RGB: Equatable {
        var r: Float, g: Float, b: Float
        static let neutral = RGB(r: 1, g: 1, b: 1)
        static let red = RGB(r: 1, g: 0, b: 0)

        /// This colour as Luma should draw it on a screen that has lost
        /// `loss` of its hue. On a red-only screen the red channel is all
        /// that shows, and white, orange and red all have it at full. So the
        /// colour is dimmed until its red channel equals a blend of all three
        /// of its channels: white stays brightest, then pale warm colours,
        /// with pure red the darkest. What was a difference in hue becomes a
        /// difference in brightness. Unchanged when `loss` is 0.
        func readable(loss: Double) -> RGB {
            guard loss > 0, r > 0.001 else { return self }
            // 0.60 r + 0.25 g + 0.15 b, written so white comes out exactly
            // white. Pure red keeps 0.6: dark enough to tell from white and
            // the paler presets, bright enough to stand off a dark panel.
            let carried = r - 0.25 * (r - g) - 0.15 * (r - b)
            let factor = 1 + (carried / r - 1) * Float(loss)
            return RGB(r: min(1, r * factor), g: min(1, g * factor), b: min(1, b * factor))
        }
    }

    static let neutralKelvin: Float = 6500
    /// Night Shift's warmest setting: the end of the everyday range.
    static let gentleKelvin: Float = 2700
    static let deepestKelvin: Float = 1000
    /// Where the everyday range ends on the slider.
    static let gentleEnd: Float = 0.66
    /// Where the Kelvin scale ends and the final blend to hard red begins.
    static let redStart: Float = 0.9

    private static let mired0 = 1_000_000 / neutralKelvin
    private static let miredGentle = 1_000_000 / gentleKelvin
    private static let mired1 = 1_000_000 / deepestKelvin

    /// The colour temperature a level shows, or nil past the Kelvin scale.
    static func kelvin(_ level: Float) -> Float? {
        let l = clamp(level)
        guard l <= redStart else { return nil }
        let mired = l <= gentleEnd
            ? mired0 + (l / gentleEnd) * (miredGentle - mired0)
            : miredGentle + ((l - gentleEnd) / (redStart - gentleEnd)) * (mired1 - miredGentle)
        return 1_000_000 / mired
    }

    /// Inverse of `kelvin`, for presets defined by temperature.
    static func level(kelvin k: Float) -> Float {
        let m = 1_000_000 / min(neutralKelvin, max(deepestKelvin, k))
        return m <= miredGentle
            ? gentleEnd * (m - mired0) / (miredGentle - mired0)
            : gentleEnd + (redStart - gentleEnd) * (m - miredGentle) / (mired1 - miredGentle)
    }

    static func rgb(_ level: Float) -> RGB {
        let l = clamp(level)
        // Exactly neutral, not float-close: "no tint" is how the gamma owner
        // knows it can leave an untouched display alone.
        guard l > 0 else { return .neutral }
        if let k = kelvin(l) { return blackbody(k) }
        let t = (l - redStart) / (1 - redStart)
        let deep = blackbody(deepestKelvin)
        return RGB(r: 1, g: deep.g * (1 - t), b: deep.b * (1 - t))
    }

    /// How much of the screen's ability to show hue a level takes away, 0...1.
    /// At deep red only the red channel is left, so two colours that differ
    /// only in green and blue (orange and white, say) look identical. Luma's
    /// own interface uses this to move from hue to brightness for contrast.
    static func hueLoss(_ level: Float) -> Double {
        Double(max(0, min(1, 1 - rgb(level).g / 0.7)))
    }

    /// "4100K", or "Red" once green and blue are on their way out.
    static func label(_ level: Float) -> String {
        guard let k = kelvin(level) else { return "Red" }
        return "\(Int((k / 50).rounded()) * 50)K"
    }

    /// Tanner Helland's fit to the Planckian locus, normalized so 6500K is
    /// exactly white. Good to a few percent over 1000–40000K, which is far
    /// tighter than any panel's own white point.
    static func blackbody(_ kelvin: Float) -> RGB {
        func raw(_ k: Float) -> (Float, Float, Float) {
            let t = Double(k) / 100
            let r: Double, g: Double, b: Double
            if t <= 66 {
                r = 255
                g = 99.4708025861 * log(t) - 161.1195681661
                b = t <= 19 ? 0 : 138.5177312231 * log(t - 10) - 305.0447927307
            } else {
                r = 329.698727446 * pow(t - 60, -0.1332047592)
                g = 288.1221695283 * pow(t - 60, -0.0755148492)
                b = 255
            }
            func c(_ v: Double) -> Float { Float(min(255, max(0, v))) }
            return (c(r), c(g), c(b))
        }
        let (r, g, b) = raw(kelvin)
        let (wr, wg, wb) = raw(neutralKelvin)
        return RGB(r: min(1, r / wr), g: min(1, g / wg), b: min(1, b / wb))
    }

    private static func clamp(_ v: Float) -> Float { v.isFinite ? min(1, max(0, v)) : 0 }

    // MARK: - Presets

    struct Preset: Identifiable {
        let name: String
        let level: Float
        var id: String { name }
    }

    /// Also the 1–5 preset shortcuts (⌃⌥ to start with), in this order.
    static let presets: [Preset] = [
        Preset(name: "Neutral", level: 0),
        Preset(name: "Golden", level: level(kelvin: 3400)),
        Preset(name: "Dusk", level: level(kelvin: 2300)),
        Preset(name: "Ember", level: level(kelvin: 1500)),
        Preset(name: "Red", level: 1),
    ]

    // MARK: - Fades

    /// How long a switch, preset or shortcut takes to change the screen.
    static let fadeDuration: TimeInterval = 0.5

    /// One frame of warmth following a moving target, `dt` seconds after the
    /// last: it closes a fixed share of the gap each moment, so it eases out,
    /// settles in about half a second, and a target that moves on mid-way
    /// (a drag after a click) is simply followed, never restarted or jumped.
    static func chase(_ current: Float, to target: Float, dt: TimeInterval) -> Float {
        let next = current + (target - current) * Float(1 - exp(-max(0, dt) / 0.1))
        return abs(target - next) < 0.0015 ? target : next
    }

    /// The same glide for the colour on screen, channel by channel. The slider's
    /// scale is not even in colour (below 2700K the hue moves about eight times
    /// faster per step, and blue is gone by 1900K), so gliding the level would
    /// crawl, lurch through the steep part, then stall. Gliding the colour moves
    /// it evenly, whatever stretch of the scale it crosses.
    static func chase(_ current: RGB, to target: RGB, dt: TimeInterval) -> RGB {
        RGB(r: chase(current.r, to: target.r, dt: dt),
            g: chase(current.g, to: target.g, dt: dt),
            b: chase(current.b, to: target.b, dt: dt))
    }

    /// Where a fade from one level to another is at `progress` (0...1): eased
    /// at both ends, through every warmth in between, so the screen glides
    /// along the same scale the slider travels rather than cross-fading.
    static func fade(from: Float, to: Float, progress: Double) -> Float {
        let p = Float(min(1, max(0, progress)))
        return from + (to - from) * (p * p * (3 - 2 * p))
    }

    // MARK: - Schedule

    /// The share of the chosen warmth to show while a manual change is held
    /// against the schedule, or nil once the hold is over (expired, or the
    /// schedule has reached full strength itself). Full strength until the
    /// schedule takes over; if it never does, a fade over the hold's last
    /// half hour rather than a snap.
    static func heldShare(ramp: Float, minutesLeft: Double) -> Float? {
        guard minutesLeft > 0, ramp < 1 else { return nil }
        return max(ramp, Float(min(1, minutesLeft / 30)))
    }

    /// How long a manual change holds: to the end of the warm window. A pick
    /// during the fade-out counts for the next window, like one made a
    /// minute after it closed.
    static func holdMinutes(minute: Int, windowEnd: Int, fade: Int = 30) -> Int {
        let wait = (((windowEnd - minute) % 1440) + 1440) % 1440
        return wait <= fade ? wait + 1440 : wait
    }

    /// How far into the warm window `minute` is, as a 0...1 ramp: 0 by day,
    /// 1 at night, fading over `fade` minutes inside both ends of the window.
    /// Minutes are since midnight; a start after the end crosses midnight,
    /// and equal times are an empty window rather than a 24-hour one.
    static func scheduleRamp(minute: Int, from: Int, to: Int, fade: Int = 30) -> Float {
        func wrap(_ m: Int) -> Int { ((m % 1440) + 1440) % 1440 }
        let length = wrap(to - from)
        let into = wrap(minute - from)
        guard length > 0, into < length else { return 0 }
        let edge = min(into, length - into)
        guard fade > 0 else { return 1 }
        return min(1, Float(edge) / Float(fade))
    }
}
