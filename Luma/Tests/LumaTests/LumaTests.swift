import Foundation
import XCTest
@testable import Luma

final class LumaTests: XCTestCase {
    func testTapRecoveryAfterDelayedPermissionGrant() {
        // Revocation must not create taps, even when both are missing.
        for hasKey in [false, true] {
            for hasScroll in [false, true] {
                XCTAssertFalse(KeyTap.needsTapRecreation(
                    trusted: false, hasKeyTap: hasKey, hasScrollTap: hasScroll))
                XCTAssertEqual(KeyTap.needsTapRecreation(
                    trusted: true, hasKeyTap: hasKey, hasScrollTap: hasScroll),
                    !hasKey || !hasScroll)
            }
        }
        // Failed creation leaves taps missing: the next watchdog tick retries.
        for _ in 0..<2 {
            XCTAssertTrue(KeyTap.needsTapRecreation(
                trusted: true, hasKeyTap: false, hasScrollTap: false))
        }
        XCTAssertFalse(KeyTap.needsTapRecreation(
            trusted: true, hasKeyTap: true, hasScrollTap: true))
    }

    func testTapIsNeverRecreatedWithoutTrust() {
        for hasKey in [false, true] {
            for hasScroll in [false, true] {
                XCTAssertFalse(KeyTap.needsTapRecreation(
                    trusted: false, hasKeyTap: hasKey, hasScrollTap: hasScroll))
            }
        }
        XCTAssertTrue(KeyTap.needsTapRecreation(trusted: true, hasKeyTap: false, hasScrollTap: true))
        XCTAssertFalse(KeyTap.needsTapRecreation(trusted: true, hasKeyTap: true, hasScrollTap: true))
    }

    func testTapBreakerTripsOnRepeatedStallsOnly() {
        var breaker = TapBreaker()
        let t0 = Date()
        XCTAssertTrue(breaker.strike(at: t0))
        XCTAssertTrue(breaker.strike(at: t0.addingTimeInterval(30)))
        // Strikes age out of the window, so occasional stalls never trip it.
        XCTAssertTrue(breaker.strike(at: t0.addingTimeInterval(95)))
        XCTAssertFalse(breaker.tripped)
        XCTAssertTrue(breaker.strike(at: t0.addingTimeInterval(100)))
        // Third strike inside one minute trips, and it stays tripped.
        XCTAssertFalse(breaker.strike(at: t0.addingTimeInterval(110)))
        XCTAssertTrue(breaker.tripped)
        XCTAssertFalse(breaker.strike(at: t0.addingTimeInterval(500)))
    }

    func testAppleReconnectRecovery() {
        let fallback = DisplayInfo(id: 42, name: "Studio Display", builtin: false,
                                   backend: .gamma, brightness: 0.1,
                                   excluded: false, uuid: nil)
        var display = fallback
        var clears = 0
        let clear: (UInt32) -> Bool = { id in
            XCTAssertEqual(id, 42)
            clears += 1
            return true
        }
        // The first probe happens before DisplayServices is ready.
        BrightnessController.recoverAppleBackend(&display, subZero: false,
                                                 read: { _ in nil }, clearGamma: clear)
        XCTAssertEqual(display, fallback)
        XCTAssertEqual(clears, 0)
        // The next input recovers without opening a menu, using the actual
        // panel level rather than stepping from the old software dim value.
        BrightnessController.recoverAppleBackend(&display, subZero: false,
                                                 read: { _ in 0.6 }, clearGamma: clear)
        XCTAssertEqual(display.backend, .apple)
        XCTAssertEqual(display.brightness, 0.6)
        XCTAssertEqual(display.confirmedBrightness, 0.6)
        XCTAssertEqual(display.writeGen, 1)
        XCTAssertEqual(clears, 1)

        display = fallback
        BrightnessController.recoverAppleBackend(&display, subZero: true,
                                                 read: { _ in 0 }, clearGamma: clear)
        XCTAssertEqual(display.brightness, BrightnessController.subZeroTail)
        // A software fallback's 10% must never become a sub-zero tail value.
        XCTAssertEqual(BrightnessController.splitSubZero(display.brightness).gamma, 1)

        display = fallback
        BrightnessController.recoverAppleBackend(&display, subZero: false,
                                                 read: { _ in 0.6 }, clearGamma: { _ in false })
        XCTAssertEqual(display, fallback)
        for invalid: Float in [.nan, .infinity, -1, 2] {
            BrightnessController.recoverAppleBackend(&display, subZero: false,
                                                     read: { _ in invalid }, clearGamma: clear)
            XCTAssertEqual(display, fallback)
        }
        for backend: Backend in [.apple, .ddc] {
            display = fallback
            display.backend = backend
            BrightnessController.recoverAppleBackend(&display, subZero: false,
                read: { _ in XCTFail("Must not probe an active hardware backend"); return 0.6 },
                clearGamma: clear)
            XCTAssertEqual(display.backend, backend)
        }
        display = fallback
        display.excluded = true
        BrightnessController.recoverAppleBackend(&display, subZero: false,
            read: { _ in XCTFail("Excluded displays must stay untouched"); return 0.6 },
            clearGamma: clear)
        XCTAssertEqual(display.backend, .gamma)
    }

    func testSubZeroMapping() {
        let zero = BrightnessController.splitSubZero(0)
        XCTAssertEqual(zero.backlight, 0)
        XCTAssertEqual(zero.gamma, GammaDimmer.floor)

        let threshold = BrightnessController.splitSubZero(0.30)
        XCTAssertEqual(threshold.backlight, 0, accuracy: 0.0001)
        XCTAssertEqual(threshold.gamma, 1)

        let full = BrightnessController.splitSubZero(1)
        XCTAssertEqual(full.backlight, 1)
        XCTAssertEqual(full.gamma, 1)

        for logical: Float in [0.30, 0.50, 0.75, 1] {
            let hardware = BrightnessController.splitSubZero(logical).backlight
            XCTAssertEqual(
                BrightnessController.logicalLevel(backlight: hardware, subZero: true),
                logical,
                accuracy: 0.0001
            )
        }

        XCTAssertEqual(
            BrightnessController.logicalLevel(backlight: 0, previous: 0.12, subZero: true),
            0.12
        )
        XCTAssertEqual(
            BrightnessController.logicalLevel(backlight: 0, previous: 0.75, subZero: true),
            BrightnessController.subZeroTail
        )

        // Enabling and disabling sub-zero preserves every physical backlight
        // value in the hardware portion of the logical range.
        for hardware: Float in stride(from: 0, through: 1, by: 0.05) {
            let logical = BrightnessController.logicalLevel(backlight: hardware, subZero: true)
            XCTAssertEqual(BrightnessController.splitSubZero(logical).backlight,
                           hardware, accuracy: 0.0001)
        }
    }

    func testSavedLevelCoordinateRecoveryAndCompatibility() {
        var hardware = SavedLevel(value: 0.5, space: .hardware)
        XCTAssertEqual(hardware.resolve(for: .ddc, subZero: true), 0.65, accuracy: 0.0001)
        XCTAssertEqual(hardware.space, .subZero)
        XCTAssertEqual(hardware.resolve(for: .ddc, subZero: false), 0.5, accuracy: 0.0001)
        XCTAssertEqual(hardware.space, .hardware)

        var gamma = SavedLevel(value: 0.4, space: .gamma)
        XCTAssertEqual(gamma.resolve(for: .gamma, subZero: true), 0.4)
        XCTAssertEqual(gamma.space, .gamma)

        var legacy = SavedLevel(value: 0.7, space: nil)
        XCTAssertEqual(legacy.resolve(for: .apple, subZero: true), 0.7)
        XCTAssertEqual(legacy.space, .subZero)

        let entries = [
            "display-a": hardware,
            "display-b": gamma,
            "display-legacy": legacy,
        ]
        let raw = ConfigFiles.encodeSavedLevels(entries)
        // Old builds still decode the file as [String: Float]; reserved
        // marker keys simply cannot match a real display UUID.
        XCTAssertEqual(raw["display-a"], hardware.value)
        XCTAssertEqual(ConfigFiles.decodeSavedLevels(raw), entries)

        // If a downgraded build changes only the real value, its old marker
        // is rejected instead of double-mapping that value after re-upgrade.
        var changedByOldBuild = raw
        changedByOldBuild["display-a"] = 0.2
        XCTAssertNil(ConfigFiles.decodeSavedLevels(changedByOldBuild)["display-a"]?.space)

        XCTAssertNil(ConfigFiles.decodeSavedLevels(["legacy": 0.6])["legacy"]?.space)

        let bounded = ConfigFiles.decodeSavedLevels([
            "too-high": 1e30,
            "too-low": -4,
            "not-finite": .nan,
        ])
        XCTAssertEqual(bounded["too-high"]?.value, 1)
        XCTAssertEqual(bounded["too-low"]?.value, 0)
        XCTAssertNil(bounded["not-finite"])
    }

    func testDDCReadbackTolerance() {
        XCTAssertTrue(DDCWorker.readbackMatches(expected: 50, actual: 52, maximum: 100))
        XCTAssertFalse(DDCWorker.readbackMatches(expected: 50, actual: 53, maximum: 100))
        XCTAssertTrue(DDCWorker.readbackMatches(expected: 128, actual: 133, maximum: 255))
        XCTAssertFalse(DDCWorker.readbackMatches(expected: 128, actual: 134, maximum: 255))
    }

    func testAutomationDefaultsOffAcrossSettingsMigration() throws {
        let decoder = JSONDecoder()
        XCTAssertFalse(try decoder.decode(Settings.self, from: Data("{}".utf8)).automationEnabled)
        XCTAssertTrue(try decoder.decode(
            Settings.self, from: Data(#"{"automationEnabled":true}"#.utf8)
        ).automationEnabled)
    }

    func testTopRightHUDPositionPersists() throws {
        let settings = try JSONDecoder().decode(
            Settings.self, from: Data(#"{"hudPosition":"top-right"}"#.utf8)
        )
        XCTAssertEqual(settings.hudPosition, .topRight)
        XCTAssertEqual(try JSONDecoder().decode(
            Settings.self, from: JSONEncoder().encode(settings)
        ).hudPosition, .topRight)
    }

    func testHUDDragMapping() {
        XCTAssertEqual(HUDController.draggedValue(from: 0.5, translation: 50, travel: 200), 0.75)
        XCTAssertEqual(HUDController.draggedValue(from: 0.5, translation: -50, travel: 200), 0.25)
        XCTAssertEqual(HUDController.draggedValue(from: 0.9, translation: 50, travel: 100), 1)
        XCTAssertEqual(HUDController.draggedValue(from: 0.1, translation: -50, travel: 100), 0)
        XCTAssertEqual(HUDController.draggedValue(from: 0.4, translation: 20, travel: 0), 0.4)
    }

    func testCommandParsing() throws {
        func setLevel(_ value: String) throws -> Float {
            guard case let .setAll(level)? = LumaCommand.parse(
                URL(string: "luma://set?level=\(value)")!
            ) else {
                throw CommandTestError.didNotParse
            }
            return level
        }

        XCTAssertEqual(try setLevel("1"), 0.01, accuracy: 0.0001)
        XCTAssertEqual(try setLevel("1.01"), 0.0101, accuracy: 0.0001)
        XCTAssertEqual(try setLevel("40"), 0.4, accuracy: 0.0001)
        XCTAssertEqual(try setLevel("100"), 1, accuracy: 0.0001)

        guard case let .setDisplay(uuid, displayLevel)? = LumaCommand.parse(
            URL(string: "luma://set?display=display-1&level=75")!
        ) else { return XCTFail("display command did not parse") }
        XCTAssertEqual(uuid, "display-1")
        XCTAssertEqual(displayLevel, 0.75, accuracy: 0.0001)

        guard case let .warm(warmth, enabled)? = LumaCommand.parse(
            URL(string: "luma://warm?level=40")!
        ) else { return XCTFail("warm command did not parse") }
        XCTAssertEqual(try XCTUnwrap(warmth), 0.4, accuracy: 0.0001)
        XCTAssertEqual(enabled, true)

        guard case let .pause(paused)? = LumaCommand.parse(URL(string: "luma://pause?on=0")!) else {
            return XCTFail("pause command did not parse")
        }
        XCTAssertEqual(paused, false)

        guard case let .profile(profile)? = LumaCommand.parse(
            URL(string: "luma://profile/Work/Deep")!
        ) else { return XCTFail("profile command did not parse") }
        XCTAssertEqual(profile, "Work/Deep")

        XCTAssertNil(LumaCommand.parse(URL(string: "https://set?level=0.5")!))
        XCTAssertNil(LumaCommand.parse(URL(string: "luma://set")!))
        for value in ["NaN", "-1", "101"] {
            XCTAssertNil(LumaCommand.parse(URL(string: "luma://set?level=\(value)")!))
            XCTAssertNil(LumaCommand.parse(URL(string: "luma://warm?level=\(value)")!))
        }
        XCTAssertNil(LumaCommand.parse(URL(string: "luma://pause?on=yes")!))
        XCTAssertNil(LumaCommand.parse(URL(string: "luma://warm?on=yes")!))
    }

    private enum CommandTestError: Error { case didNotParse }

    func testUpdaterAcceptsOnlyExactReleaseAsset() throws {
        let tag = "v0.3.0-beta.1"
        let expected = "https://github.com/heymykro/luma/releases/download/\(tag)/Luma-0.3.0-beta.1.dmg"
        let release = try XCTUnwrap(Updater.parse(try releaseData(tag: tag, downloadURL: expected)))
        XCTAssertEqual(release.version, tag)
        XCTAssertEqual(release.downloadURL.absoluteString, expected)

        for untrusted in [
            "https://example.com/Luma-0.3.0-beta.1.dmg",
            "https://github.com/heymykro/other/releases/download/\(tag)/Luma-0.3.0-beta.1.dmg",
        ] {
            let fallback = try XCTUnwrap(Updater.parse(
                try releaseData(tag: tag, downloadURL: untrusted)
            ))
            XCTAssertEqual(
                fallback.downloadURL.absoluteString,
                "https://github.com/heymykro/luma/releases/tag/\(tag)"
            )
        }

        XCTAssertNil(Updater.parse(try releaseData(
            tag: "release-0.3.0",
            downloadURL: "https://github.com/heymykro/luma/releases/download/release-0.3.0/Luma-0.3.0.dmg"
        )))
    }

    func testDiagnosticsRedactsStableIdentifiers() {
        XCTAssertEqual(
            Diagnostics.redacted("write failed for display 123"),
            "write failed for display [redacted]"
        )
        XCTAssertEqual(
            Diagnostics.redacted("profile saved: Secret (2 displays)"),
            "profile saved (2 displays)"
        )
        XCTAssertEqual(
            Diagnostics.redacted("profile applied: Secret"),
            "profile applied"
        )
        XCTAssertEqual(
            Diagnostics.redacted("profile saved: Secret (2 displays) LEAK (5 displays)"),
            "profile saved (5 displays)"
        )
    }

    private func releaseData(tag: String, downloadURL: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [[
            "tag_name": tag,
            "draft": false,
            "body": "notes",
            "assets": [[
                "name": "Luma-\(tag.hasPrefix("v") ? String(tag.dropFirst()) : tag).dmg",
                "state": "uploaded",
                "size": 1_024,
                "browser_download_url": downloadURL,
            ]],
        ]])
    }

    func testVersionOrderingAndDisplay() {
        XCTAssertTrue(Version.isNewer("0.2.0", than: "0.2.0-beta.9"))
        XCTAssertTrue(Version.isNewer("v1.0.0-beta.10", than: "1.0.0-beta.9"))
        XCTAssertTrue(Version.isNewer("1.2", than: "1.1.99"))
        XCTAssertFalse(Version.isNewer("1.0.0-beta.1", than: "1.0.0"))
        XCTAssertFalse(Version.isNewer("1.0", than: "1.0.0"))
        XCTAssertTrue(Version.isPrerelease("v0.2.0-beta.2"))
        XCTAssertEqual(Version.display("v0.2.0-beta.2"), "0.2.0 beta 2")
    }

    func testScheduleRampFadesAndWraps() {
        let from = 22 * 60, to = 7 * 60
        XCTAssertEqual(Warmth.scheduleRamp(minute: 12 * 60, from: from, to: to), 0)
        XCTAssertEqual(Warmth.scheduleRamp(minute: from, from: from, to: to), 0)
        XCTAssertEqual(Warmth.scheduleRamp(minute: from + 15, from: from, to: to), 0.5, accuracy: 0.001)
        XCTAssertEqual(Warmth.scheduleRamp(minute: 2 * 60, from: from, to: to), 1)
        XCTAssertEqual(Warmth.scheduleRamp(minute: to - 15, from: from, to: to), 0.5, accuracy: 0.001)
        XCTAssertEqual(Warmth.scheduleRamp(minute: to, from: from, to: to), 0)
        XCTAssertEqual(Warmth.scheduleRamp(minute: 600, from: from, to: from), 0)
        // Same-day window, and a window shorter than both fades.
        XCTAssertEqual(Warmth.scheduleRamp(minute: 14 * 60, from: 13 * 60, to: 15 * 60), 1)
        XCTAssertLessThan(Warmth.scheduleRamp(minute: 10, from: 0, to: 20), 1)
    }

    func testManualWarmthHoldHandsOverWithoutJumps() {
        // Day pick under a 21:00–07:00 schedule: held to 07:00 next morning.
        XCTAssertEqual(Warmth.holdMinutes(minute: 16 * 60, windowEnd: 7 * 60), 15 * 60)
        // A pick in the last half hour counts for the next window.
        XCTAssertEqual(Warmth.holdMinutes(minute: 6 * 60 + 40, windowEnd: 7 * 60), 20 + 1440)
        XCTAssertEqual(Warmth.holdMinutes(minute: 7 * 60, windowEnd: 7 * 60), 1440)
        // Full strength by day and through the fade-in...
        XCTAssertEqual(Warmth.heldShare(ramp: 0, minutesLeft: 900), 1)
        XCTAssertEqual(Warmth.heldShare(ramp: 0.5, minutesLeft: 585), 1)
        // ...released exactly when the schedule reaches full, so no jump.
        XCTAssertNil(Warmth.heldShare(ramp: 1, minutesLeft: 570))
        // A window the schedule never fills fades out instead of snapping,
        // and a hold that slept through its window is simply over.
        XCTAssertEqual(try XCTUnwrap(Warmth.heldShare(ramp: 0.2, minutesLeft: 15)), 0.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(Warmth.heldShare(ramp: 0.4, minutesLeft: 6)), 0.4, accuracy: 0.001)
        XCTAssertNil(Warmth.heldShare(ramp: 0, minutesLeft: 0))
        XCTAssertNil(Warmth.heldShare(ramp: 0, minutesLeft: -120))
    }

    func testSliderSnapsOnlyNearItsPoints() {
        let points = Warmth.presets.map(\.level)
        let dusk = Warmth.level(kelvin: 2300)
        XCTAssertEqual(GradientSlider.snapped(dusk + 0.015, to: points, reach: 0.02), dusk)
        XCTAssertEqual(GradientSlider.snapped(dusk - 0.018, to: points, reach: 0.02), dusk)
        // Everywhere else is still reachable.
        XCTAssertEqual(GradientSlider.snapped(dusk + 0.05, to: points, reach: 0.02), dusk + 0.05)
        XCTAssertEqual(GradientSlider.snapped(0.55, to: points, reach: 0.02), 0.55)
        XCTAssertEqual(GradientSlider.snapped(0.99, to: points, reach: 0.02), 1)
        XCTAssertEqual(GradientSlider.snapped(0.01, to: points, reach: 0.02), 0)
        XCTAssertEqual(GradientSlider.snapped(0.3, to: [], reach: 0.5), 0.3)
    }

    func testInterfaceShiftsToBrightnessAsHueIsLost() {
        XCTAssertEqual(Warmth.hueLoss(0), 0)
        XCTAssertEqual(Warmth.hueLoss(1), 1)
        // Barely anything through Night Shift's range, most of it by 1000K.
        XCTAssertLessThan(Warmth.hueLoss(Warmth.level(kelvin: 2700)), 0.1)
        XCTAssertGreaterThan(Warmth.hueLoss(Warmth.level(kelvin: 1000)), 0.55)
        var last = 0.0
        for step in 0...100 {
            let loss = Warmth.hueLoss(Float(step) / 100)
            XCTAssertGreaterThanOrEqual(loss, last - 0.0001)
            last = loss
        }
        // With no hue lost nothing changes; white never does.
        let orange = Warmth.RGB(r: 1, g: 0.6, b: 0.2)
        XCTAssertEqual(orange.readable(loss: 0), orange)
        XCTAssertEqual(Warmth.RGB.neutral.readable(loss: 1), .neutral)
        // On a red-only screen the red channel is all there is: white, the
        // presets and pure red must each land on their own brightness, in
        // order, well clear of one another and of a dark background.
        let reds = [Warmth.RGB.neutral] + Warmth.presets.dropFirst().map { Warmth.rgb($0.level) }
        let seen = reds.map { $0.readable(loss: 1).r }
        for (lighter, darker) in zip(seen, seen.dropFirst()) {
            XCTAssertGreaterThan(lighter - darker, 0.05)
        }
        XCTAssertGreaterThan(try XCTUnwrap(seen.last), 0.4)
    }

    func testWarmthFadeIsEasedAndLandsExactly() {
        // the glide: eases out towards the target, follows a moved target, and lands exactly
        var w: Float = 0.2
        var frames = 0
        while w != 0.8, frames < 600 { w = Warmth.chase(w, to: 0.8, dt: 1.0 / 60); frames += 1 }
        XCTAssertEqual(w, 0.8)
        XCTAssertLessThan(frames, 60)            // settles within a second
        XCTAssertGreaterThan(frames, 10)         // but is not a jump
        let first = Warmth.chase(0.2, to: 0.8, dt: 1.0 / 60)
        XCTAssertGreaterThan(first, 0.2); XCTAssertLessThan(first, 0.4)
        XCTAssertEqual(Warmth.chase(0.5, to: 0.5, dt: 1.0 / 60), 0.5)
        // the colour glide moves blue evenly across the steep stretch of the scale, with no lurch:
        // no single frame takes more than a fifth of the whole change
        let from = Warmth.rgb(0.33), to = Warmth.rgb(0.8)
        var c = from, worst: Float = 0, steps = 0
        while c != to, steps < 600 {
            let next = Warmth.chase(c, to: to, dt: 1.0 / 60)
            worst = max(worst, abs(next.b - c.b) / max(0.0001, abs(to.b - from.b)))
            c = next; steps += 1
        }
        XCTAssertEqual(c, to)
        XCTAssertLessThan(worst, 0.2)
        XCTAssertEqual(Warmth.fade(from: 0, to: 0.8, progress: 0), 0)
        XCTAssertEqual(Warmth.fade(from: 0, to: 0.8, progress: 1), 0.8)
        XCTAssertEqual(Warmth.fade(from: 0, to: 0.8, progress: 7), 0.8)
        XCTAssertEqual(Warmth.fade(from: 0.8, to: 0, progress: 0.5), 0.4, accuracy: 0.0001)
        // Slow out of the start and into the end, never overshooting.
        XCTAssertLessThan(Warmth.fade(from: 0, to: 1, progress: 0.1), 0.1)
        XCTAssertGreaterThan(Warmth.fade(from: 0, to: 1, progress: 0.9), 0.9)
        var last: Float = 0
        for step in 0...20 {
            let level = Warmth.fade(from: 0, to: 1, progress: Double(step) / 20)
            XCTAssertGreaterThanOrEqual(level, last)
            XCTAssertLessThanOrEqual(level, 1)
            last = level
        }
    }

    func testWarmthReachesHardRed() {
        XCTAssertEqual(Warmth.rgb(0), .neutral)
        XCTAssertEqual(Warmth.rgb(1), .red)
        XCTAssertEqual(Warmth.rgb(5), .red)
        XCTAssertEqual(Warmth.rgb(.nan), .neutral)
        XCTAssertEqual(Warmth.label(0), "6500K")
        XCTAssertEqual(Warmth.label(Warmth.redStart), "1000K")
        XCTAssertEqual(Warmth.label(1), "Red")
        XCTAssertEqual(Warmth.label(Warmth.level(kelvin: 3400)), "3400K")
        // Night Shift's whole range is the first two thirds of the slider;
        // the deeper stretch and red come after it.
        XCTAssertEqual(Warmth.label(Warmth.gentleEnd), "2700K")
        XCTAssertEqual(Warmth.level(kelvin: 2700), Warmth.gentleEnd, accuracy: 0.0001)
        XCTAssertEqual(Warmth.gentleEnd, 0.66, accuracy: 0.0001)
        XCTAssertLessThan(Warmth.level(kelvin: 4100), 0.3)
        for k: Float in [6000, 4100, 2700, 2300, 1500, 1050] {
            XCTAssertEqual(try XCTUnwrap(Warmth.kelvin(Warmth.level(kelvin: k))), k, accuracy: 1)
        }
        // Warmer never brings blue or green back.
        var last = Warmth.rgb(0)
        for step in 1...100 {
            let c = Warmth.rgb(Float(step) / 100)
            XCTAssertEqual(c.r, 1, accuracy: 0.0001)
            XCTAssertLessThanOrEqual(c.g, last.g + 0.0001)
            XCTAssertLessThanOrEqual(c.b, last.b + 0.0001)
            last = c
        }
        XCTAssertEqual(Warmth.presets.map(\.name), ["Neutral", "Golden", "Dusk", "Ember", "Red"])
        XCTAssertEqual(Warmth.presets.map(\.level), Warmth.presets.map(\.level).sorted())
    }

    func testWarmthSettingsMigrateAndClamp() throws {
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"subZero":true}"#.utf8))
        XCTAssertFalse(old.warmthOn)
        XCTAssertEqual(old.warmthSchedule, .always)
        XCTAssertFalse(old.flickerFree)
        XCTAssertFalse(old.presetHotkeys)
        XCTAssertEqual(old.presetModifiers, .controlOption)
        let odd = try JSONDecoder().decode(Settings.self, from: Data(
            #"{"warmth":7,"warmFrom":-30,"warmTo":1500,"warmthSchedule":"lunar"}"#.utf8))
        XCTAssertEqual(odd.warmth, 1)
        XCTAssertEqual(odd.warmFrom, 1410)
        XCTAssertEqual(odd.warmTo, 60)
        XCTAssertEqual(odd.warmthSchedule, .always)
    }

    func testPresetShortcutsKeepTheirSettingAndKeys() throws {
        // A 0.3.0 file that saved the shortcuts on keeps them on; an unknown
        // pair from a newer Luma falls back to ⌃⌥ without losing the rest.
        let saved = try JSONDecoder().decode(Settings.self, from: Data(
            #"{"presetHotkeys":true,"presetModifiers":"hyper","subZero":true}"#.utf8))
        XCTAssertTrue(saved.presetHotkeys)
        XCTAssertEqual(saved.presetModifiers, .controlOption)
        XCTAssertTrue(saved.subZero)
        var s = Settings()
        s.presetModifiers = .optionCommand
        let back = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.presetModifiers, .optionCommand)

        XCTAssertEqual(Set(PresetModifiers.allCases.map(\.symbols)).count, PresetModifiers.allCases.count)
        XCTAssertEqual(Set(PresetModifiers.allCases.map(\.carbonMask)).count, PresetModifiers.allCases.count)
    }

    func testWarmthKeysUseTheirOwnModifier() throws {
        let fresh = Settings()
        XCTAssertEqual(fresh.warmthModifier, .control)
        XCTAssertEqual(fresh.warmthMask, CGEventFlags.maskControl.rawValue)
        // Missing from an older file: on, with Control. Unknown: the same.
        let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"warmthModifier":"fn"}"#.utf8))
        XCTAssertEqual(old.warmthModifier, .control)
        var s = Settings()
        s.warmthModifier = .off
        XCTAssertEqual(s.warmthMask, 0)
        // The same key as the flip modifier keeps its flip meaning only.
        s.warmthModifier = .option
        s.flipModifier = .option
        XCTAssertEqual(s.warmthMask, 0)
        s.flipModifier = .command
        XCTAssertEqual(s.warmthMask, CGEventFlags.maskAlternate.rawValue)
        XCTAssertEqual(WarmthModifier.allCases.compactMap(\.modifier).count, FlipModifier.allCases.count)
    }

    func testFloorWatchOffersDarkerOnlyOnAClearWish() {
        var w = FloorWatch()
        XCTAssertFalse(w.record(value: 0, previous: 0.0625, now: 0))   // reaching the bottom is not a wish
        XCTAssertFalse(w.record(value: 0, previous: 0, now: 0.4))       // one push past it
        XCTAssertFalse(w.record(value: 0, previous: 0, now: 0.8))       // two
        XCTAssertTrue(w.record(value: 0, previous: 0, now: 1.2))        // three: offer
        XCTAssertFalse(w.record(value: 0, previous: 0, now: 1.6))       // counts again from here
        var slow = FloorWatch()
        XCTAssertFalse(slow.record(value: 0, previous: 0, now: 0))
        XCTAssertFalse(slow.record(value: 0, previous: 0, now: 5))      // too far apart
        var up = FloorWatch()
        XCTAssertFalse(up.record(value: 0, previous: 0, now: 0))
        XCTAssertFalse(up.record(value: 0.0625, previous: 0, now: 0.3)) // went back up: start over
        XCTAssertFalse(up.record(value: 0, previous: 0.0625, now: 0.6))
        XCTAssertFalse(up.record(value: 0, previous: 0, now: 0.9))
        XCTAssertFalse(up.record(value: 0, previous: 0, now: 1.2))
        // holding the key (auto-repeat) or scrolling past the bottom is one press, not many
        var held = FloorWatch()
        XCTAssertFalse(held.record(value: 0, previous: 0.0625, now: 0))
        for i in 1...40 { XCTAssertFalse(held.record(value: 0, previous: 0, now: Double(i) * 0.05)) }
    }

    func testGreetingByTimeOfDay() {
        XCTAssertEqual(Greeting.words(hour: 9, fullName: "Sam Lee").title, "Good morning, Sam.")
        XCTAssertEqual(Greeting.words(hour: 14, fullName: "Sam Lee").line, "Luma is here to help\nbrighten your day.")
        XCTAssertEqual(Greeting.words(hour: 20, fullName: "Sam").title, "Good evening, Sam.")
        XCTAssertEqual(Greeting.words(hour: 2, fullName: "").title, "Hello.")
        // an account name that is not a name gets no name
        XCTAssertEqual(Greeting.words(hour: 9, fullName: "user123").title, "Good morning.")
    }

    func testLoginLaunchStaysQuiet() {
        // marked by macOS as a login item: quiet, whatever else
        XCTAssertTrue(LaunchAtLogin.startedByLogin(marked: true, loginItemOn: false, sinceLogin: nil))
        // unmarked, but the login item is on and the user logged in moments ago: quiet
        XCTAssertTrue(LaunchAtLogin.startedByLogin(marked: false, loginItemOn: true, sinceLogin: 12))
        // opened by hand: later in the session, with the login item off, or with no login record
        XCTAssertFalse(LaunchAtLogin.startedByLogin(marked: false, loginItemOn: true, sinceLogin: 600))
        XCTAssertFalse(LaunchAtLogin.startedByLogin(marked: false, loginItemOn: false, sinceLogin: 12))
        XCTAssertFalse(LaunchAtLogin.startedByLogin(marked: false, loginItemOn: true, sinceLogin: nil))
        XCTAssertFalse(LaunchAtLogin.startedByLogin(marked: false, loginItemOn: true, sinceLogin: -5))
    }

    func testRetiredSunsetScheduleBecomesSetTimes() throws {
        // test builds of 0.3.0 could save "sunset"; it must stay a schedule, on the default 21:00–07:00
        let was = try JSONDecoder().decode(Settings.self, from: Data(#"{"warmthSchedule":"sunset","warmthOn":true}"#.utf8))
        XCTAssertEqual(was.warmthSchedule, .custom)
        XCTAssertEqual(was.warmFrom, 21 * 60)
        XCTAssertEqual(was.warmTo, 7 * 60)
        let saved = try JSONEncoder().encode(was)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("sunset"))
    }

    func testUpdateIsOfferedOnlyWhileNewer() {
        XCTAssertEqual(Updater.pending("v0.3.0", current: "0.2.0-beta.3"), Version.display("v0.3.0"))
        XCTAssertNotNil(Updater.pending("v0.2.0", current: "0.2.0-beta.3"))
        // Installing it, or a stale or empty default, ends the offer.
        XCTAssertNil(Updater.pending("v0.3.0", current: "0.3.0"))
        XCTAssertNil(Updater.pending("v0.2.0-beta.2", current: "0.2.0-beta.3"))
        XCTAssertNil(Updater.pending("", current: "0.2.0-beta.3"))
    }

    func testKeyRouteNeverDeadensTheBuiltIn() {
        func d(_ id: CGDirectDisplayID, builtin: Bool = false, backend: Backend = .ddc,
               excluded: Bool = false) -> DisplayInfo {
            DisplayInfo(id: id, name: "", builtin: builtin, backend: backend,
                        brightness: 1, excluded: excluded, uuid: nil)
        }
        typealias C = BrightnessController
        let desk = [d(1), d(2, backend: .none), d(3, builtin: true, backend: .apple, excluded: true)]
        // all displays: adjust while anything is controllable, else hand back
        XCTAssertEqual(C.keyRoute(displays: desk, underPointer: false, pointerDisplay: nil), .adjust)
        XCTAssertEqual(C.keyRoute(displays: [desk[2]], underPointer: false, pointerDisplay: nil), .passThrough)
        // under pointer: a controllable display adjusts, the built-in included
        XCTAssertEqual(C.keyRoute(displays: desk, underPointer: true, pointerDisplay: 1), .adjust)
        XCTAssertEqual(C.keyRoute(displays: [d(3, builtin: true, backend: .apple)],
                                  underPointer: true, pointerDisplay: 3), .adjust)
        // an excluded or unmanaged built-in goes back to macOS, which dims that same panel
        XCTAssertEqual(C.keyRoute(displays: desk, underPointer: true, pointerDisplay: 3), .passThrough)
        XCTAssertEqual(C.keyRoute(displays: [d(3, builtin: true, backend: .none)],
                                  underPointer: true, pointerDisplay: 3), .passThrough)
        // an external Luma can't change is dropped: macOS would dim the built-in instead
        XCTAssertEqual(C.keyRoute(displays: desk, underPointer: true, pointerDisplay: 2), .swallow)
        XCTAssertEqual(C.keyRoute(displays: [d(1, excluded: true), desk[2]],
                                  underPointer: true, pointerDisplay: 1), .swallow)
        XCTAssertEqual(C.keyRoute(displays: desk, underPointer: true, pointerDisplay: 99), .swallow)
        XCTAssertEqual(C.keyRoute(displays: desk, underPointer: true, pointerDisplay: nil), .swallow)
        // a desktop Mac with a Studio Display: pointing at a screen Luma can't change must not dim the Studio Display
        let studio = d(4, backend: .apple)
        XCTAssertEqual(C.keyRoute(displays: [studio, d(1, excluded: true)], underPointer: true, pointerDisplay: 1), .swallow)
        XCTAssertEqual(C.keyRoute(displays: [studio, d(2, backend: .none)], underPointer: true, pointerDisplay: 2), .swallow)
        // with no built-in to protect (desktop Mac, closed lid, list not scanned yet) the key goes back
        XCTAssertEqual(C.keyRoute(displays: [d(1, excluded: true)], underPointer: true, pointerDisplay: 1), .passThrough)
        XCTAssertEqual(C.keyRoute(displays: [d(1, backend: .none)], underPointer: true, pointerDisplay: 1), .passThrough)
        XCTAssertEqual(C.keyRoute(displays: [], underPointer: true, pointerDisplay: 5), .passThrough)
        XCTAssertEqual(C.keyRoute(displays: [], underPointer: false, pointerDisplay: nil), .passThrough)
    }

    func testGlideEasesAndLands() {
        typealias C = BrightnessController
        // lands exactly, whichever way it is going, and never overshoots
        XCTAssertEqual(C.glideLevel(from: 0.5, to: 0.5625, progress: 0), 0.5)
        XCTAssertEqual(C.glideLevel(from: 0.5, to: 0.5625, progress: 1), 0.5625)
        XCTAssertEqual(C.glideLevel(from: 0.5, to: 0.25, progress: 7), 0.25)
        XCTAssertEqual(C.glideLevel(from: 0.5, to: 0.25, progress: -1), 0.5)
        var last: Float = 0.8
        for step in 1...12 {
            let level = C.glideLevel(from: 0.8, to: 0.2, progress: Double(step) / 12)
            XCTAssertLessThanOrEqual(level, last)
            XCTAssertGreaterThanOrEqual(level, 0.2)
            last = level
        }
        // quick away, soft landing: most of the distance is covered in the first half
        XCTAssertGreaterThan(C.glideLevel(from: 0, to: 1, progress: 0.5), 0.8)
        // the first frame already moves, so a press is felt at once
        XCTAssertGreaterThan(C.glideLevel(from: 0, to: 1, progress: C.glideFrame / C.glideDuration), 0.2)
    }
}
