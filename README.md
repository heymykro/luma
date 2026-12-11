# Luma for Mac

**Control external monitor brightness from your Mac keyboard, and warm your screens past Night Shift.**

Free and MIT licensed. There is no licence key, account, trial or paid tier, and the app never asks for one.

macOS ships no brightness control at all for non-Apple monitors, routes plain
brightness keys to the built-in panel first, and hides Apple-external control
behind a Ctrl+key shortcut that custom keyboards can't even send. Luma is a
small, free, open-source menu-bar app that just does the thing:

- **Per-display sliders + an "All Displays" master slider** in an adaptive light/dark menu-bar popover (no dock icon). When displays differ, the master says **Mixed** and stays where you last left it instead of showing a misleading average.
- **Keyboard brightness keys work across supported displays**: route them to *all displays* or *the display under your mouse pointer*; hold a modifier (**⌥** by default, configurable: ⌥/⌃/⇧/⌘) to temporarily use the other routing.
- **Multiple control paths**: built-in panels and supported Apple displays use Apple's native brightness path; compatible external monitors use DDC/CI on Apple Silicon.
- Works with **any keyboard**: standard brightness keys (HID consumer usages), Apple-style media keys (including rotary knobs on QMK/VIA boards), and optional F14/F15 legacy keys.
- **Warmth that cuts blue light**: one slider from 6500K down to 1000K, warmer than Night Shift goes, with pure red (green and blue fully off) at the far end if you want it. Presets (Neutral, Golden, Dusk, Ember, Red) sit in the panel, and on **⌃⌥1–5** from any app once you turn the shortcuts on in Settings → Warmth (where you can pick other modifier keys if ⌃⌥ is taken). Hold ⌃ with the brightness keys to warm or cool the screen. Keep it on, or let it fade in at hours you set.
- **Display health**: **Flicker-free** holds the built-in backlight at full power and dims in software, so a PWM panel never strobes at low brightness. **Reduce dithering** turns off the display pipe's temporal dithering.
- **Sub-zero dimming**: keep going past the hardware backlight floor via the display's gamma table where macOS permits gamma control.
- **Presets**: named snapshots of every display's brightness plus warmth ("Day", "Movie"), applied from the right-click menu or, when enabled, a `luma://profile/<name>` URL.
- **Opt-in `luma://` automation**: enable **Allow luma:// links** to use `set`, `up`, `down`, `warm`, `profile/<name>`, and `pause` from Shortcuts, Raycast, or a shell script. It is off by default.
- **On-screen indicator** (a pill, glass on macOS 26, at the top centre, top right, or vertical from the left/right edge; drag it to set brightness), scroll the menu bar icon to adjust, hotplug detection with brightness restore, in-app update checks, launch at login, no telemetry, no accounts, no caps.

> **Public beta.** It works on the hardware it has been tested on, and DDC
> monitors vary wildly. If yours misbehaves, open an issue with ⚙ → Copy
> Diagnostics attached. Diagnostics redact display names, stable UUIDs, and
> profile names, but still contain technical state that you should review.

## Roadmap

What's next, what's parked, and the known gaps: [ROADMAP.md](ROADMAP.md).
Feature ideas go in [issues](https://github.com/heymykro/luma/issues/new).

## Requirements

**Apple Silicon only** (M1 and later), macOS 13 Ventura or newer.

Intel Macs are not supported yet. macOS exposes a monitor's DDC channel through
an entirely different API there (`IOFramebuffer` + `IOI2CSendRequest` rather
than `IOAVService`), and that backend isn't written. It will ship when it can be
tested on real Intel hardware rather than before.

## Install

Homebrew:

```sh
brew install --cask heymykro/tap/luma
```

The fully qualified name trusts only this cask. Do not run
`brew trust heymykro/tap`: that grants every current and future item in the tap
permission to execute as your user.

Or grab the latest build from [Releases](../../releases) and drag Luma to
Applications.

Luma releases are intentionally anonymous: an ad-hoc signature plus hardened
runtime seals the bundle for integrity, but carries no Developer ID or Team ID
and is not notarized. The seal detects changes after the build; it does not
authenticate the publisher, and Apple has not scanned or approved the app. After the first
blocked launch, use **System Settings → Privacy & Security → Open Anyway** and
confirm. On older macOS versions, Control-click **Luma.app → Open → Open** is
the fallback. Do not remove its quarantine attribute.

An ad-hoc identity changes when the binary changes, so an update may require
Accessibility again. Before replacing `0.2.0-beta.2`, remove its old Luma entry
from **System Settings → Privacy & Security → Accessibility** because that beta
used a legacy identifier-only requirement. Install the new build and grant it
access from Luma's popover. For later updates, repeat this only if brightness
keys stop working.

### Permissions

- **Accessibility**: required for keyboard brightness keys and the scroll-over-menu-bar shortcut. The active event tap receives key-down and media-key events, handles brightness keys, and immediately passes other keys through; a separate listen-only tap handles scrolling. Luma does not store or transmit key events. Sliders work without this permission. Current source explains the grant first and waits for you to click **Grant Access…** in the popover; the already-published beta may prompt immediately.

The `luma://` URL scheme is disabled by default. Enabling it exposes an
unauthenticated local automation interface, so enable it only when needed and
open Luma links only from software and websites you trust.

### Uninstall

Disable **Launch at login** in Luma before uninstalling, then run
`brew uninstall --cask luma` or remove the app. Remove Luma from Accessibility
in System Settings if you also want to revoke that OS permission. If an earlier
beta asked for your location, remove Luma from Location Services too.

## Repository layout

The app lives in [`Luma/`](Luma/): AppKit and SwiftUI on Swift Package Manager,
no webview, no dependencies, and a download image of about 2 MB, most of it the
Liquid Glass icon.

Every engine constant carries its reasoning in a comment beside it, because
almost none of it is documented anywhere: retry counts, write spacing, the
checksum seeds, why reads pass a different sub-address than writes. Change one
and read the comment first.

### Swift app layout (`Luma/Sources/Luma/`)

| Directory | Contents |
|---|---|
| `Engine/` | `AppleBrightness` (DisplayServices, runtime-loaded) · `Warmth` (Kelvin-to-red colour math, presets, schedule fade) · `Dither` (framebuffer dithering switch) · `DDCService` (IOAVService I2C transport + display matching) · `DDCWorker` (single I2C thread, last-value-wins coalescing, self-healing) · `GammaDimmer` (one table per display: sub-zero tail, DDC-less fallback, warmth tint) · `DisplayManager` (topology, classification, geometry) · `BrightnessController` (routing, rescan, restore-on-reconnect) · `HotplugWatcher` |
| `Input/` | `KeyTap` (CGEventTap: both key event routes, scroll-over-tray, flip modifier, watchdog) · `Hotkeys` (warmth preset shortcuts, ⌃⌥1–5 or another chosen pair, Carbon hot keys, no Accessibility needed) · `Accessibility` |
| `State/` | `Settings` (Codable JSON in the config dir) · `Profiles` (saved presets: named per-display snapshots) · `AppModel` (what the panel and Settings show) · `Store` (thread-safe canonical state) |
| `UI/` | `StatusPanelController` (the panel) · `PopoverView` (SwiftUI) · `WarmthControls` · `Components` · `Greeting` (the launch greeting) · `SettingsView` · `TrayIcon` (the drawn sunrise gauge) · `HUDController` |
| `Support/` | `Commands` (the `luma://` vocabulary) · `ConfigWatcher` (live reload of hand-edited JSON) · `Updater` + `Version` (release checks) · `LaunchAtLogin` (SMAppService) · `Diagnostics` · `Log` |

## How it works

| Display | Path |
|---|---|
| Built-in panel, Apple Studio Display, Pro Display XDR, LG UltraFine | `DisplayServices.framework` (private API, same path Control Center uses), loaded at runtime; gamma is touched only for warmth and sub-zero dimming, on top of the display's own table |
| Compatible external monitors | DDC/CI over I²C via `IOAVService` (Apple Silicon), resolved at runtime |
| DDC-less display that accepts gamma tables | Software dimming only; HDR, DisplayLink, AirPlay, Sidecar, and mirrored displays may reject this path |

Keyboard interception is an active `CGEventTap` that receives key-down and
media-key events, consumes recognized brightness keys, and immediately passes
everything else through. Recognized routes are plain keycodes 144/145 (most
third-party keyboards) and `NX_SYSDEFINED` media-key events (Apple keyboards
and some boards/knobs on recent macOS). DDC writes are coalesced
last-value-wins on a dedicated worker thread with retry/self-healing, because
Apple Silicon I²C is flaky by nature (~30% raw read failure is normal).

Because Luma uses private Apple frameworks, it can never ship in the Mac App
Store; that's why every serious brightness tool in this category is
distributed outside it too.

## Known limitations

- Apple Silicon only (the DDC path uses `IOAVService`; Intel would need an `IOFramebuffer` backend).
- DDC doesn't pass through DisplayLink docks and some USB hubs.
- Monitors must have DDC/CI enabled in their OSD menu.
- HDMI ports on M1 / base M2 Macs have quirky DDC support.
- Not yet run on a MacBook Pro with a camera island (the 2026 OLED models). The indicator and menu-bar geometry come from what macOS reports for each screen, never from a model name, so it should fit; if it doesn't, attach **Copy Diagnostics**, which lists that geometry. **Help wanted:** I don't have that model to test on, so reports and pull requests from someone who does are very welcome ([#2](https://github.com/heymykro/luma/issues/2)). The indicator's placement is in `Luma/Sources/Luma/UI/HUDController.swift`.

## Building

### Swift app (the release)

`swift build` needs Xcode 26 or its Command Line Tools (the macOS 26 SDK). `make app` and `make release` also compile the app icon with `actool`, which comes only with the full Xcode 26 app, so select it first: `sudo xcode-select -s /Applications/Xcode.app`.

```sh
cd Luma
make app        # local build -> build/Luma.app (local or ad-hoc signature)
swift build     # compile check / debug binary
open Package.swift  # to work in Xcode
```

`make release` deliberately produces an anonymous ad-hoc release and refuses a
certificate identity:

```sh
make release
```

First bump `CFBundleShortVersionString` and `CFBundleVersion` in
`Luma/Resources/Info.plist`; the target refuses to overwrite the published
`0.2.0-beta.2` identity. The target verifies the arm64 binary, strict code
integrity, ad-hoc signature and hardened runtime, absence of a Team ID,
cdhash-based designated requirement, ZIP contents, disk image, and SHA-256
checksums before promoting a publishable set to `build/release-out/`.
Promotion restores the prior verified set if it fails, and an incomplete set
never receives a `READY` marker.
`READY` records local artifact integrity; it is not an Apple trust or
notarization result.

After a successful run, upload all of these from `build/release-out/`:

- `Luma-<version>.dmg` for the updater and Homebrew cask
- `Luma.dmg` for the website's stable latest-download URL
- `Luma-<version>.zip` and `Luma.zip`
- `Luma-<version>.sha256`

Do not upload files from `build/` itself or from `release-stage/`.

Beta tags must still be published as the repository's latest non-prerelease
release. The in-app updater reads prereleases, but the website's stable download
URL and Homebrew livecheck intentionally follow GitHub's `latest` release.

## Contributing

Issues and PRs welcome. Ground rules to keep the app what it is:

- **Small and single-purpose.** Brightness in, brightness out. Features that need their own settings window probably belong in another app.
- **Engine changes need the "why".** The DDC/tap code is full of deliberate timing and retry choices; each one has a comment beside it. Keep the comments truthful.
- **No new dependencies** without a very good reason; the app currently has zero.
- **No telemetry, ever.**

## License

[MIT](LICENSE)
