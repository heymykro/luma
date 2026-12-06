import Foundation
import XCTest
@testable import Luma

final class LumaTests: XCTestCase {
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

    func testScheduleWrappingAndContainment() {
        XCTAssertEqual(
            NightShift.Time(hour: 0, minute: 0).advanced(byMinutes: -15),
            NightShift.Time(hour: 23, minute: 45)
        )
        XCTAssertEqual(
            NightShift.Time(hour: 23, minute: 50).advanced(byMinutes: 15),
            NightShift.Time(hour: 0, minute: 5)
        )

        let from = NightShift.Time(hour: 22, minute: 0)
        let to = NightShift.Time(hour: 7, minute: 0)
        XCTAssertTrue(NightShift.customScheduleContains(.init(hour: 22, minute: 0), from: from, to: to))
        XCTAssertTrue(NightShift.customScheduleContains(.init(hour: 6, minute: 59), from: from, to: to))
        XCTAssertFalse(NightShift.customScheduleContains(.init(hour: 7, minute: 0), from: from, to: to))
        XCTAssertFalse(NightShift.customScheduleContains(.init(hour: 12, minute: 0), from: from, to: to))
        XCTAssertFalse(NightShift.customScheduleContains(from, from: from, to: from))

        XCTAssertEqual(NightShift.kelvin(for: -1), 5500)
        XCTAssertEqual(NightShift.kelvin(for: 0.5), 4100)
        XCTAssertEqual(NightShift.kelvin(for: 2), 2700)
    }

    func testSolarTimesAtEquinoxAndPolarDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let equinox = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 20, hour: 12
        )))
        let times = try XCTUnwrap(SolarTimes.riseAndSet(latitude: 0, longitude: 0, on: equinox))
        XCTAssertEqual(times.sunset.timeIntervalSince(times.sunrise) / 3600, 12, accuracy: 0.2)

        let solstice = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 6, day: 21, hour: 12
        )))
        XCTAssertNil(SolarTimes.riseAndSet(latitude: 78.22, longitude: 15.63, on: solstice))
    }
}
