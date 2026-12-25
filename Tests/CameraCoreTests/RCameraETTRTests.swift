@testable import CameraCore
import XCTest

final class LogETTRSettingsTests: XCTestCase {
    func testExistingSettingsGetRWaterETTRWithoutChangingTheAutoMotionSwitch() throws {
        let empty = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(empty.logETTR, 0.7)
        XCTAssertTrue(empty.autoMotion)
        let disabled = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"autoMotion":false}"#.utf8))
        XCTAssertFalse(disabled.autoMotion)
        XCTAssertEqual(disabled.logETTR, 0.7)
    }

    func testAllETTRChoicesSurviveSavingAndReloading() throws {
        for bias in AppSettings.logETTRChoices {
            var settings = AppSettings()
            settings.logETTR = bias
            let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertEqual(decoded.logETTR, bias)
        }
    }

    func testETTRFromSettingsIsClampedAndMalformedValuesUseTheDefault() throws {
        for (json, expected) in [(#"{"logETTR":-2}"#, 0.0), (#"{"logETTR":9}"#, 1.5), (#"{"logETTR":"invalid"}"#, 0.7)] {
            let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
            XCTAssertEqual(decoded.logETTR, expected)
        }
    }
}

final class RWaterExposureIntegrationTests: XCTestCase {
    private let limits = CineExposure.Limits(minISO: 50, maxISO: 6400, minDuration: 1.0 / 20000, maxDuration: 1.0 / 3)

    /// A delayed camera meter, and the same velocity/last-command feedback used by the session controller.
    func testGlideTracksDarkerThenBrighterLightAtVideoFrameRates() throws {
        for fps in [24, 30, 60, 120] {
            let interval = max(1.0 / Double(fps), 1.0 / 60)
            let reference = 1.0 / Double(fps * 2)
            var setting = CineExposure.Setting(iso: 400, duration: reference)
            var history = [400.0, 400, 400]
            var velocity = 0.0
            for target in [1600.0, 200] {
                for _ in 0 ..< Int(6 / interval) {
                    let offset = log2(history[history.count - 3] / target)
                    let previous = setting
                    let decision = MotionExposure.step(
                        mode: .motion, current: setting, offset: offset, fps: fps, limits: limits,
                        policy: .holdShutter, velocity: velocity, interval: interval
                    )
                    setting = try XCTUnwrap(decision.setting)
                    velocity = decision.velocity
                    history.append(setting.iso)
                    XCTAssertEqual(setting.duration, reference, accuracy: 1e-12, "ISO has room: hold 180° at \(fps) fps")
                    XCTAssertLessThanOrEqual(abs(log2(setting.iso / previous.iso)), MotionExposure.glideSpeed * interval + 1e-9)
                }
                XCTAssertEqual(log2(setting.iso / target), 0, accuracy: 0.12, "converges at \(fps) fps")
            }
        }
    }

    func testHighlightGuardRemovesOnlyTheETTRPushAndTheLoopFollows() throws {
        let reference = 1.0 / 60
        var setting = CineExposure.Setting(iso: 400 * pow(2, 0.7), duration: reference)
        var history = Array(repeating: setting.iso, count: 3)
        var velocity = 0.0
        var guardrail = HighlightGuard(bias: 0.7)
        for frame in 0 ..< 180 {
            if frame % 8 == 0 { guardrail.update(target: 0.7, clippedShare: 0.05) }
            let offset = log2(history[history.count - 3] / 400)
            let decision = MotionExposure.step(
                mode: .motion, current: setting, offset: offset, fps: 30, limits: limits,
                policy: .holdShutter, bias: guardrail.bias, velocity: velocity, interval: 1.0 / 30
            )
            setting = try XCTUnwrap(decision.setting)
            velocity = decision.velocity
            history.append(setting.iso)
            XCTAssertGreaterThanOrEqual(guardrail.bias, 0)
            XCTAssertEqual(setting.duration, reference, accuracy: 1e-12)
        }
        XCTAssertEqual(guardrail.bias, 0)
        XCTAssertEqual(log2(setting.iso / 400), 0, accuracy: 0.12, "returns to the camera's target")
    }
}

final class MotionRecoveryTests: XCTestCase {
    func testThirtyFPSReturnsFromFiftiethToSixtieth() throws {
        let limits = CineExposure.Limits(minISO: 50, maxISO: 6400, minDuration: 1.0 / 20000, maxDuration: 1.0 / 3)
        for iso in [200.0, 6400.0] {
            var current = CineExposure.Setting(iso: iso, duration: 1.0 / 50)
            var velocity = 0.0
            for _ in 0..<120 {
                let error = log2(current.iso * current.duration / (iso / 50))
                let step = MotionExposure.step(mode: .motion, current: current, offset: error,
                    fps: 30, limits: limits, policy: .holdShutter, velocity: velocity, interval: 1.0 / 30)
                let next = try XCTUnwrap(step.setting)
                XCTAssertLessThanOrEqual(abs(log2(next.iso * next.duration / (current.iso * current.duration))), 0.050001)
                current = next
                velocity = step.velocity
            }
            XCTAssertEqual(CineExposure.shutterAngle(duration: current.duration, fps: 30), 180)
            XCTAssertEqual(current.iso, min(iso * 1.2, limits.maxISO), accuracy: 0.01)
        }
    }

    func testNativeHandoffPreservesExposureEvenWithDelayedOffset() throws {
        let limits = CineExposure.Limits(minISO: 54, maxISO: 5184, minDuration: 1.0 / 20000, maxDuration: 1.0 / 3)
        let current = CineExposure.Setting(iso: 54, duration: 1.0 / 188)
        for offset in [-4.0, -0.5, 0, 0.5, 4] {
            let first = MotionExposure.step(mode: .native, current: current, offset: offset,
                                            fps: 30, limits: limits, policy: .holdShutter)
            let setting = try XCTUnwrap(first.setting)
            XCTAssertEqual(setting.iso * setting.duration, current.iso * current.duration, accuracy: 1e-8)
        }
    }

    func testProbeRejectsExposureChangesUnrelatedToTheCommand() {
        for offset in [Double.nan, .infinity, -2, 1.5, -0.21, 0.21] {
            XCTAssertEqual(MotionExposure.Meter.sign(before: 0, after: offset, stops: 0.6), 0)
        }
    }

    func testWindowInLogStopsBeforeISOReaches118() {
        // Observed 30 fps sequence, with simulated reversed metering and compressed Log luma.
        var watch = MeterWatch()
        let start = CineExposure.Setting(iso: 54, duration: 1.0 / 188)
        XCTAssertFalse(watch.check(offset: -0.3, pictureLuma: 0.48, current: start))
        XCTAssertTrue(watch.check(offset: -1.6, pictureLuma: 0.57, current: .init(iso: 54, duration: 1.0 / 70)))
    }

    func testGlideWithInvertedMeterRecoversInBothDirections() throws {
        let limits = CineExposure.Limits(minISO: 54, maxISO: 5184, minDuration: 1.0 / 20000, maxDuration: 1.0 / 3)
        for fps in [24, 30, 60, 120] {
            for sign in [-1.0, 1.0] {
                let interval = 1.0 / Double(min(fps, 60))
                var current = CineExposure.Setting(iso: 500, duration: CineExposure.shutter(fps: fps))
                var watch = MeterWatch()
                var velocity = 0.0
                var recovered = false
                var luma = 0.45
                for tick in 0 ..< Int(5 / interval) {
                    let change = log2(current.iso / 500)
                    let offset = sign * 0.4 - change
                    if tick % max(1, Int(0.2 / interval)) == 0 { luma = 0.45 + change * 0.09 }
                    if watch.check(offset: offset, pictureLuma: luma, current: current) {
                        XCTAssertLessThan(abs(change), 1.1)
                        recovered = true
                        break
                    }
                    let next = MotionExposure.step(mode: .motion, current: current, offset: offset, fps: fps,
                                                   limits: limits, policy: .holdShutter, velocity: velocity, interval: interval)
                    current = try XCTUnwrap(next.setting)
                    velocity = next.velocity
                }
                XCTAssertTrue(recovered)
            }
        }
    }

    func testNormalCorrectionAndActualDarknessDoNotTripGuard() {
        for direction in [-1.0, 1.0] {
            var watch = MeterWatch()
            for step in 0 ... 100 {
                let change = direction * Double(step) / 25
                let current = CineExposure.Setting(iso: 400 * pow(2, change), duration: 1.0 / 60)
                XCTAssertFalse(watch.check(offset: change - 4 * direction, pictureLuma: 0.45 + change * 0.07, current: current))
            }
        }
        var watch = MeterWatch()
        for step in 0 ... 60 {
            let ev = Double(step) / 20
            XCTAssertFalse(watch.check(offset: -1 - ev, pictureLuma: 0.4 - ev * 0.1,
                                       current: .init(iso: 400 * pow(2, ev), duration: 1.0 / 60)))
        }
    }
}
