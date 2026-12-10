# Changelog

All notable changes to Luma are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and Luma uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **Warmth to hard red.** Warmth now goes from 6500K to 1000K in equal perceptual steps and on to pure red, with green and blue fully off. Luma writes it into each display's gamma table alongside sub-zero dimming, so the two compose in one write and a calibrated display keeps its calibration.
- **Warmth presets** in the panel: Neutral, Golden, Dusk, Ember and Red, also on **⌃⌥1–5** from any app (no Accessibility access needed; can be switched off in Settings).
- **A faded warmth schedule**: always, sunset to sunrise, or custom times, fading in and out over 30 minutes. A manual change outside the window holds until the schedule next turns over.
- **Flicker-free built-in display**: holds the backlight at full power and dims in software, so a PWM panel never strobes at low brightness.
- **Reduce display dithering**: turns off the display pipe's temporal dithering on Apple Silicon.
- Saved presets now carry warmth as well as brightness. `luma://warm?level=100` is hard red.

- **A two-slider panel.** Warmth runs blue to red with its presets as notches under the track; one brightness slider drives every display, or the one you pick from its title. The panel never changes height. Saved presets moved to the right-click menu.

### Fixed

- **Revoking Accessibility while Luma was running froze all keyboard and mouse input until a restart.** Luma left its key interceptor installed after losing permission, and macOS kept routing input through it. Luma now removes the interceptor within moments of a revoke, never installs one without permission, and re-creates it only after access is granted again.
- **A slow moment could turn into a repeating freeze.** When macOS switched off Luma's interceptor for being slow, Luma switched it straight back on. It now re-enables only a limited number of times; after three timeouts or stalls in a minute it removes itself and pauses keyboard control until you choose Resume.
- The brightness-key handler no longer asks WindowServer for the pointer position while every keystroke waits on it; it uses the position carried by the event.
- Luma's safety checks moved off the thread that handles your keystrokes, and its scroll listener now runs only while the pointer is over the menu-bar icon instead of waking Luma for every scroll in every app.
- A brightness key that Luma passes through to macOS now has its key-up passed through too.
- After an automatic pause, the right-click menu offers **Resume Keyboard & Scroll Control**.
- Scrolling over the menu-bar icon no longer stops working when the pointer is in the lower part of the icon on a notched display; the menu-bar height is now measured, not assumed.
- Warmth and software dimming are repainted straight after wake, display wake and resolution changes; they could vanish until the panel was opened.
- A software dim could stick on a display after its brightness was raised elsewhere, and warmth could leak onto displays Luma was told to leave alone.
- One failed read after wake no longer demotes a working DDC monitor to software dimming.
- Dragging the warmth slider no longer rewrites the settings file on every movement; opening the panel scans the displays once, and closing it not at all.
- Closing the panel with Esc hands keyboard focus back to the app you were in.
- The update alert can no longer stack or stall the app while it waits; a `luma://` link that launches Luma is no longer dropped.

### Changed

- Luma no longer drives macOS Night Shift. If you turned it on through an earlier Luma, switch it off in Control Center so it doesn't stack with Luma's warmth.
- The warmth card keeps one fixed height in every state; custom schedule times moved to Settings.

## [0.2.0-beta.3] - 2026-08-08

### Changed

- Automation is disabled by default and must be explicitly enabled before `luma://` commands are accepted.
- Anonymous release artifacts are built in an isolated staging directory and promoted only after their ad-hoc signature, hardened runtime, arm64 binary, archives, disk image, and checksums are verified.
- Interactive panel rows gain a subtle highlight under the pointer.

### Fixed

- Brightness state now distinguishes requested, confirmed, logical, and hardware levels so failed or superseded DDC writes cannot corrupt the UI or saved state.
- Saved levels and profiles carry mapping metadata and remain stable across sub-zero toggles, interrupted saves, hot reloads, and downgrade/re-upgrade cycles.
- DDC writes use read-back verification and terminal reconciliation, while gamma ownership, display rescans, wake restoration, and exclusions are serialized consistently.
- Update downloads are constrained to the expected GitHub repository and versioned asset, with HTTPS, response, content-type, and size validation.
- Diagnostics redact display identities and user-supplied profile names, and Accessibility permission is requested only after an in-app explanation.
- The panel, dialogs, keyboard paths, slider updates, and launch-at-login state have improved accessibility, failure reporting, and event coalescing.

## [0.2.0-beta.2] - 2026-07-24

_Native brightness stays native, with a clearer panel for mixed displays and warmth._

### Changed

- **Mixed display brightness is explicit.** Adjusting one monitor now leaves **All Displays** at its last setting and labels it **Mixed**, instead of moving the master slider to an unexplained average. Touching the master makes every display agree again.
- **The panel follows macOS appearance.** Light and dark modes now use adaptive materials, text, borders, sliders, and controls rather than a dark-only HUD treatment.
- **Warmth has one master switch.** Turning Warmth on arms its selected schedule; turning it off disables warmth and its schedule. A **Warm now** switch temporarily overrides a custom schedule without deleting it.
- **Custom times are easier to set.** Hour and minute menus replace repeated 15-minute stepping, with larger click targets and five-minute precision.

### Fixed

- **Normal Apple and DDC brightness changes no longer rewrite the display's gamma table.** Gamma is touched only for sub-zero dimming or a software-only display, so hardware-backed displays continue through their native brightness path.
- Custom warmth schedules now reconcile immediately when their mode or times change, including schedules that cross midnight.
- The panel stays anchored at the menu bar while Warmth expands or collapses; its toggle no longer slides out of place.
- Slider fills, thumbs, mixed states, and colour transitions now stay aligned at every value, including 100%.

## [0.2.0-beta.1] - 2026-07-23

_Screen warmth, driven through macOS Night Shift._

### Added

- **Screen warmth.** A warmth slider in the panel, backing directly onto macOS Night Shift rather than a gamma tint of Luma's own. Because it's a separate stage from the sub-zero dimmer, warmth and dimming compose instead of fighting, and it survives sleep, wake, and display changes for free. The slider reads out both strength and colour temperature (e.g. `50% · 4100K`).
- **Warmth schedule.** Off, sunset-to-sunrise, or custom times, set from the same card. Pick **Sunset** and Luma shows tonight's actual sunset and sunrise, computed on-device from a one-time, low-accuracy location fix. Decline location and it falls back to a plain label; Luma does not retain the coordinates.
- **`luma://warm`.** Drive warmth from Shortcuts or a script: `luma://warm?level=40` sets and turns it on, `luma://warm?on=false` turns it off, bare `luma://warm` toggles.
- **Update checks while running.** Luma now checks for a newer release on an hourly tick, not only at launch, so a menu-bar app left running for weeks still hears about a release. Still at most once a day, still silent unless there's something newer, still no telemetry.

### Fixed

- Corrected the app's size claim in prior notes: the bundle is under 1 MB.

## [0.1.0-beta.1] - 2026-07-21

_First public beta: native Swift, under 1 MB, zero dependencies._

### Added

- **Brightness keys for every display.** Your keyboard's brightness keys: and third-party keyboards, media keys, and QMK/VIA rotary knobs: now adjust every screen, not just the built-in panel. Apple displays (built-in, Studio Display, Pro Display XDR, UltraFine) go through Apple's native path; everything else over DDC/CI, including on Apple Silicon.
- **Route keys where you mean.** Adjust all displays at once, or just the one under your pointer. Hold a modifier (⌥ by default, configurable) to flip to the other routing for a single press.
- **Sub-zero dimming.** A "Dim below minimum" toggle takes any slider below the hardware floor with a software gamma stage: a too-bright panel can finally go dark at night. Displays with no hardware control path (DisplayLink, mirrored, DDC disabled) become software-dimmable too, instead of uncontrollable.
- **A menu bar icon that's a gauge.** A half-sun on a horizon whose rays track brightness: 3 dim, 7 full, a moon when a screen is blacked out. It animates as you adjust.
- **Notch-style HUD.** A pill that shows the level on the display you're looking at: top, or vertical from the left/right edge. On notched MacBooks it becomes the notch, sliding out from behind it.
- **Menu bar control deck.** Right-click for presets, per-display levels, pause, and exclusions. Left-click for sliders. Scroll over the icon to adjust. Save named profiles ("Day", "Movie", "Present") and apply them anywhere.
- **Automation, no CLI needed.** A `luma://` URL scheme (`set`, `up`/`down`, `profile`, `pause`) drives Luma from Shortcuts, Raycast, or any script. Hand-edit `settings.json` and it applies live.
- **Stays out of your way.** No dock icon, launch at login, restore-on-reconnect for DDC monitors that reset on power-cycle, and a flight-recorder log in Copy Diagnostics for bug reports.

- **A settings menu in the panel.** The gear beside the Luma wordmark opens profiles, display refresh, diagnostics, update checks, and quit: everything that doesn't earn a permanent row, without hunting for a right-click.
- **Updates that explain themselves.** Luma checks GitHub once a day and, when there's something newer, shows the release notes inline with a Download button. No Sparkle, no background daemon, no telemetry: and you can skip a version.
- **The build you're on, in plain sight.** The panel footer shows the version and links to the changelog.
- **Switches you can read at a glance.** A toggle that's on carries the same warm fill as the buttons beside it, instead of the system switch's near-identical on and off states.

### Fixed

- **DDC reads never worked.** The I2C read passed the write sub-address instead of `0`, so every monitor returned garbage.
- **DDC went to the wrong monitor.** External ports were paired to displays by enumeration order; they're matched by the panel's own EDID identity now.
- **Read requests carried a bad checksum**, which stricter monitors reject. Packets are sent twice now, as every other implementation does.
- **Mirrored displays were unreachable.** Every member of a mirror set is controllable now.
- **Sliders that did nothing.** Displays that refuse a gamma table (AirPlay, Sidecar, DisplayLink) were still given a software-dimming slider.
- **Waking from sleep lost the restore.** The DDC bus is unresponsive for seconds after wake; the restore now waits.
- **The menu bar icon froze while dragging a slider.**

### Notes

- Apple Silicon, macOS 13+. Free forever, MIT-licensed, no telemetry, no accounts, no caps.
- This historical build shipped without a Developer ID. Current releases remain intentionally ad-hoc signed and use macOS's per-app **Open Anyway** flow; clearing quarantine is not recommended.
