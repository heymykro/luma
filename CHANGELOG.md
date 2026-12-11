# Changelog

All notable changes to Luma are documented here.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and Luma uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.1] - 2026-12-12

_Warmth on the brightness keys, and preset shortcuts that stay out of your way. 0.3.0 switched ⌃⌥1–5 on for everyone, which could clash with shortcuts you already use in other apps. 0.3.1 leaves them off until you turn them on, and lets you pick other keys. Nothing new is taken over: warmth on the brightness keys uses keys Luma already handles._

### Updating from 0.3.0

- Quit Luma, drag the new Luma to Applications, and allow it once under System Settings → Privacy & Security → Open Anyway.
- Grant Accessibility again. Each release is a new build to macOS, so the old permission doesn't carry over even though it may still look switched on. Remove the old Luma entry under Privacy & Security → Accessibility, then click Grant Access in Luma's panel. If the brightness keys still don't respond, quit Luma and open it again.
- If you used ⌃⌥1–5, turn the preset shortcuts back on in Settings → Warmth, under Presets.

### Added

- **Warmth on the brightness keys**: hold ⌃ and press brightness up to warm the screen, or brightness down to cool it. The on-screen indicator shows warmth while you do, and you can drag it too. Pick another key, or turn it off, in Settings → General, under Brightness keys.

### Changed

- **Warmth preset shortcuts are off until you turn them on**, in Settings → Warmth, under Presets. The change is there to keep Luma easy to live with: global shortcuts on by default can quietly take a combination you already use in another app. If you used them in 0.3.0, check they're still on there.
- **Pick the keys for them**: ⌃⌥1–5 to start with, or ⌃⇧, ⌥⇧, ⌃⌘ or ⌥⌘ with 1–5, if another app already uses ⌃⌥ with a number. Brightness keys work as before.

## [0.3.0] - 2026-12-12

_Luma's own warmth for cutting blue light at night, a simpler panel and a new Settings window. Still a beta: Apple Silicon only, not notarized, and DDC monitors vary. Also carries the hardening prepared as 0.2.0-beta.3, which was never published._

### Updating from 0.2.0-beta.2

- Quit Luma, then drag the new Luma to Applications.
- macOS will block the first open: System Settings → Privacy & Security → Open Anyway. Don't clear quarantine with `xattr`.
- Remove the old Luma entry under Privacy & Security → Accessibility, then click Grant Access in Luma's panel. Do this even if the brightness keys still work: the old beta's grant was tied to the app's identifier, not to this build.
- Luma no longer uses macOS Night Shift. If an earlier Luma left Night Shift on or on a schedule, open System Settings → Displays → Night Shift, turn it off and set Schedule to Off, so it doesn't stack with Luma's warmth. Your earlier warmth level and schedule lived in Night Shift and don't carry over: set them again in Luma.
- `luma://` links are now off by default. If you use them from Shortcuts or scripts, turn on **Allow luma:// links** in Settings, under More.

### Added

- **Warmth that cuts blue light.** Luma now has its own warmth on supported displays, from 6500K down to 1000K, warmer than Night Shift goes, and on to pure red with green and blue fully off. Two thirds of the slider covers the everyday range down to 2700K. Luma writes it into each supported display's gamma table together with sub-zero dimming, on top of the display's existing table instead of replacing it, so a calibrated display normally keeps its calibration.
- **Warmth presets** in the panel: Neutral, Golden, Dusk, Ember and Red, also on **⌃⌥1–5** from any app (no Accessibility access needed; can be switched off in Settings).
- **A faded warmth schedule**: always on, or between two times you set (21:00 to 07:00 to start with), fading in and out over 30 minutes. A manual change outside the window holds until the schedule next turns over. Set both times the same and the schedule never warms; the panel says Never.
- **Flicker-free built-in display**: holds the display at its full brightness setting and dims in software instead. May use more battery, and overrides auto-brightness on the built-in display while on.
- **Reduce dithering**: asks the display to stop temporal dithering (Apple Silicon). Smooth gradients may show faint bands.
- Profiles are now called presets and save warmth as well as brightness. Apply or save them from the right-click menu; manage them in Settings, under Displays. They left the panel. `luma://profile/<name>` still works.
- **A simpler panel.** One brightness card with a slider per display under an All Displays master, and one warmth slider with its presets beneath. The panel keeps its height as you use it.
- **A Settings window**: General, Displays, Warmth and More pages in the panel's style, with one-line rows and short captions. Key routing, indicator position, dimming below the minimum and the warmth schedule moved there from the panel.
- **Readable in red.** The panel, Settings and the on-screen indicator stay legible when the display shows only its red channel.
- **A hint when you want it darker.** Keep pressing brightness down at the very bottom and a small hint under the on-screen indicator shows you Dim below the minimum in Settings.
- The panel header shows the version beside the name, and an **Update** button beside the gear when a newer release exists.

### Changed

- **Brightness keys glide.** On the built-in display, Apple displays and software-dimmed screens, a key press now eases to the new level over a fifth of a second instead of jumping. DDC monitors still step, because each write to them is slow and verified.
- **Warmth glides too.** Clicking further along the warmth slider, a preset or the switch eases the screen to the new warmth instead of snapping; a drag still follows your finger.
- **Opening Luma shows it's running.** Open it from Finder, Spotlight or the Dock and the panel drops open with a short greeting and a sunrise, then the greeting lifts away to show the controls. A launch at login stays quiet.
- **A new app icon** in Liquid Glass. On macOS 26 it follows the Dark, Clear and Tinted icon styles. The icon is why the download is now about 2 MB, up from under 1 MB: alongside the glass, it carries full-size pictures of itself for older macOS and for places that can't draw glass.
- **A new on-screen indicator.** It is now a pill that sits below the menu bar and camera housing instead of merging with the notch. On macOS 26 it's the same glass as macOS's own brightness indicator. It can also sit at the top right, and you can drag it to set brightness.
- Luma no longer drives macOS Night Shift; see Updating above.
- The warmth schedule moved to Settings, under Warmth. The panel keeps the switch, the slider and the presets.
- The sunset-to-sunrise schedule is gone, and Luma no longer asks for your location. The schedule runs between two times you set. If you allowed Location for an earlier beta, Luma no longer uses it: you can switch it off under System Settings → Privacy & Security → Location Services.
- `luma://` links are now off by default. Earlier betas ran them with no switch; turn on **Allow luma:// links** in Settings, under More, to keep existing Shortcuts and scripts working.
- `luma://` levels are always 0 to 100. Fractions such as 0.5 are no longer read as 50%, and out-of-range values are ignored. `luma://warm?level=100` is now pure red; Night Shift's warmest setting is about 66.
- With keys set to the display under the pointer, a key aimed at a display Luma can't control no longer dims the built-in display instead.
- Building from source now needs Xcode 26 (the macOS 26 SDK). Luma still runs on macOS 13 and later.
- Anonymous release artifacts are built in an isolated staging directory and promoted only after their ad-hoc signature, hardened runtime, arm64 binary, archives, disk image, and checksums are verified.

### Fixed

- **Revoking Accessibility while Luma was running froze all keyboard and mouse input until a restart.** Luma left its key interceptor installed after losing permission, and macOS kept routing input through it. Luma now removes the interceptor within moments of a revoke, never installs one without permission, and re-creates it only after access is granted again.
- **A slow moment could turn into a repeating freeze.** When macOS switched off Luma's interceptor for being slow, Luma switched it straight back on. It now re-enables only a limited number of times; after three timeouts or stalls in a minute it removes itself and pauses keyboard control until you choose Resume.
- The brightness-key handler no longer asks WindowServer for the pointer position while every keystroke waits on it; it uses the position carried by the event.
- Luma's safety checks moved off the thread that handles your keystrokes, and its scroll listener now runs only while the pointer is over the menu-bar icon instead of waking Luma for every scroll in every app.
- A brightness key that Luma passes through to macOS now has its key-up passed through too.
- After an automatic pause, the right-click menu offers **Resume Keyboard & Scroll Control**.
- Scrolling over the menu-bar icon no longer stops working when the pointer is in the lower part of the icon on a notched display; the menu-bar height is now measured, not assumed.
- Software dimming comes back straight after wake, display wake and resolution changes; it could stay off for several seconds after wake, or until brightness was next changed.
- A software dim could stick on a display after its brightness was raised elsewhere.
- One failed read after wake no longer demotes a working DDC monitor to software dimming.
- A monitor that never answers brightness requests, and stalls for seconds trying (seen through some HDMI hubs and on TV-style screens), no longer goes missing from Luma. It shows up with software dimming, and Luma stops asking it, so it can't hold up other displays.
- The update alert can no longer stack or stall the app while it waits; a `luma://` link that launches Luma is no longer dropped.
- Brightness state now distinguishes requested, confirmed, logical, and hardware levels so failed or superseded DDC writes cannot corrupt the UI or saved state.
- Saved levels and profiles carry mapping metadata and remain stable across sub-zero toggles, interrupted saves, hot reloads, and downgrade/re-upgrade cycles.
- DDC writes use read-back verification and terminal reconciliation, while gamma ownership, display rescans, wake restoration, and exclusions are serialized consistently.
- The update check accepts only a well-formed HTTPS JSON reply from GitHub's API (status, host, content type, 1 MB cap). Download opens only the exact versioned DMG link in this repository, or the release page if the asset metadata is missing or malformed. Luma opens the link in the browser; it does not download or verify the file itself. A failed check no longer suppresses retries for a day.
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
