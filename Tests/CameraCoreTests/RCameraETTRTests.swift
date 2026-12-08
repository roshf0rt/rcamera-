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
