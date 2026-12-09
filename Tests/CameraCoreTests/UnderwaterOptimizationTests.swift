import XCTest
@testable import CameraCore

final class UnderwaterOptimizationTests: XCTestCase {
    private let photo = FormatDescriptor(index: 0, width: 1920, height: 1440, maxFPS: 60, maxPhotoPixels: 12_000_000)

    private func needsPhysical(_ mode: CaptureMode = .video, fps: Int = 30, log: Bool = false,
                               resolution: PhotoResolution = .mp12, formats: [FormatDescriptor]? = nil) -> Bool {
        UnderwaterProfile.needsPhysicalCamera(mode: mode, format: VideoFormat(width: 1920, height: 1080, fps: fps),
            appleLog: log, photoResolution: resolution, virtualFormats: formats ?? [photo])
    }

    func testNormalPhotoAndVideoKeepTheSameVirtualCamera() {
        XCTAssertFalse(needsPhysical(.photo))
        XCTAssertFalse(needsPhysical(fps: 30))
        XCTAssertFalse(needsPhysical(fps: 60))
        XCTAssertTrue(needsPhysical(formats: []), "a phone without a virtual device still has a physical fallback")
    }

    func testHighFPSAndUnsupportedFrameRateGapsUseACapablePhysicalCamera() {
        XCTAssertTrue(needsPhysical(fps: 120))
        let gapped = FormatDescriptor(index: 0, width: 1920, height: 1440, maxFPS: 60,
            maxPhotoPixels: 12_000_000, frameRateRanges: [24 ... 30, 60 ... 60])
        XCTAssertTrue(needsPhysical(fps: 50, formats: [gapped]))
        XCTAssertFalse(needsPhysical(fps: 60, formats: [gapped]))
    }

    func testNativeHandoffsNeverSilentlyRemoveAppleLog() {
        XCTAssertTrue(needsPhysical(log: true))
        let log = FormatDescriptor(index: 1, width: 1920, height: 1080, maxFPS: 60, supportsAppleLog: true)
        XCTAssertFalse(needsPhysical(log: true, formats: [photo, log]))
        XCTAssertTrue(needsPhysical(fps: 120, log: true, formats: [photo, log]))
    }

    func test48MPFallsBackOnlyWhenTheVirtualCameraCannotDeliverIt() {
        XCTAssertTrue(needsPhysical(.photo, resolution: .mp48))
        let large = FormatDescriptor(index: 1, width: 1920, height: 1440, maxFPS: 30, maxPhotoPixels: 48_000_000)
        XCTAssertFalse(needsPhysical(.photo, resolution: .mp48, formats: [photo, large]))
        XCTAssertFalse(needsPhysical(.video, resolution: .mp48), "a photo preference must not force a physical video input")
    }

    func testRapidVirtualLensChangesDoNotReconfigureOrInterruptRecording() throws {
        var machine = CameraStateMachine(configuration: CameraConfiguration(mode: .video, format: .hd1080p30, lens: .wide))
        XCTAssertEqual(try machine.handle(.startRecordingTap), [.startVideoRecording])
        _ = try machine.handle(.videoRecordingDidStart)
        for _ in 0 ..< 100 {
            for lens in [LensID.ultraWide, .wide, .telephoto, .wide] {
                XCTAssertTrue(try machine.handle(.updateZoomLens(lens)).isEmpty)
                XCTAssertEqual(machine.phase, .videoRecording)
                XCTAssertEqual(machine.configuration.lens, lens)
            }
        }
        XCTAssertEqual(try machine.handle(.stopRecordingTap), [.stopVideoRecording])
        _ = try machine.handle(.videoRecordingDidFinish)
        XCTAssertTrue(try machine.handle(.updateZoomLens(.ultraWide)).isEmpty)
        XCTAssertEqual(machine.phase, .idle)
    }

    func testVirtualZoomCannotPretendToSwitchToTheFrontCameraOrRaceAModeChange() throws {
        var machine = CameraStateMachine(configuration: CameraConfiguration(mode: .photo, format: .hd1080p30, lens: .wide))
        XCTAssertThrowsError(try machine.handle(.updateZoomLens(.front)))
        XCTAssertEqual(machine.configuration.lens, .wide)
        _ = try machine.handle(.switchMode(.video))
        XCTAssertThrowsError(try machine.handle(.updateZoomLens(.telephoto)))
        XCTAssertEqual(machine.phase, .reconfiguringMode)
        XCTAssertEqual(machine.configuration.lens, .wide)
    }

    func testZoomMathStaysContinuousAcrossEveryNativeLensBoundary() {
        let factors: [LensID: Double] = [.ultraWide: 1, .wide: 2, .telephoto: 10]
        let focals = factors.mapValues { 24 * $0 / factors[.wide]! }
        let stops = ZoomStop.photoStops(focalLengths: focals, digital: .x2, normalize: false)
        XCTAssertEqual(stops.map(\.label), ["0.5", "1", "2", "5"])
        for target in [0.5, 0.99, 1, 1.01, 4.99, 5, 10] {
            for lens in [LensID.ultraWide, .wide, .telephoto] {
                let factor = ZoomStop(lens: lens, label: "").factor(focalLengths: focals, normalize: false)
                let digital = target / factor
                let nativeAbsolute = factors[lens]! * digital / factors[.wide]!
                XCTAssertEqual(nativeAbsolute, target, accuracy: 0.000001, "the physical handoff must not jump due to rounded focal labels")
            }
        }
    }

    func testNativePhotoRotationIncludesFrontAndLandscapeAngles() {
        XCTAssertEqual(DeviceOrientation.portrait.captureRotation(portraitAngle: 90), 90)
        XCTAssertEqual(DeviceOrientation.landscapeLeft.captureRotation(portraitAngle: 90), 0)
        XCTAssertEqual(DeviceOrientation.landscapeRight.captureRotation(portraitAngle: 90), 180)
        XCTAssertEqual(DeviceOrientation.landscapeLeft.captureRotation(portraitAngle: 270), 180)
        XCTAssertEqual(DeviceOrientation.landscapeRight.captureRotation(portraitAngle: 270), 0)
        XCTAssertEqual(DeviceOrientation.landscapeLeft.captureRotation(portraitAngle: 0), 270)
    }

    func testUpdatingExistingInstallsEnablesBalancedCaptureAndKeepsRecordingChoices() {
        var settings = AppSettings()
        settings.underwaterRevision = 2
        settings.photoCaptureQuality = .speed
        settings.separateCameras = true
        settings.videoResolution = .uhd4K
        settings.videoFPS = 60
        settings.videoBitrate = .mbps100
        settings.videoStabilization = .cinematic
        settings.appleLogVideo = true
        UnderwaterProfile.prepare(&settings)
        XCTAssertEqual(settings.underwaterRevision, UnderwaterProfile.revision)
        XCTAssertEqual(settings.photoCaptureQuality, .balanced)
        XCTAssertFalse(settings.separateCameras)
        XCTAssertEqual(settings.videoResolution, .uhd4K)
        XCTAssertEqual(settings.videoFPS, 60)
        XCTAssertEqual(settings.videoBitrate, .mbps100)
        XCTAssertEqual(settings.videoStabilization, .cinematic)
        XCTAssertTrue(settings.appleLogVideo)
        XCTAssertFalse(settings.instantGrade)
    }

    func testOpenGateRequiresAHighResolutionFourByThreeStreamAtTheRequestedRate() {
        let cropped = FormatDescriptor(index: 1, width: 3840, height: 2160, maxFPS: 60, supportsAppleLog: true)
        let full = FormatDescriptor(index: 2, width: 4032, height: 3024, maxFPS: 30, supportsAppleLog: true,
            frameRateRanges: [24 ... 30])
        let formats = [photo, cropped, full]
        XCTAssertEqual(FormatChooser.openGateFormat(formats, fps: 25, appleLog: true), full)
        XCTAssertNil(FormatChooser.openGateFormat(formats, fps: 60, appleLog: false))
        let gate = VideoFormat(width: 3840, height: 2160, fps: 30, openGate: true)
        XCTAssertFalse(UnderwaterProfile.needsPhysicalCamera(mode: .video, format: gate, appleLog: true,
            photoResolution: .mp12, virtualFormats: formats))
        XCTAssertTrue(UnderwaterProfile.needsPhysicalCamera(mode: .video, format: gate, appleLog: true,
            photoResolution: .mp12, virtualFormats: [photo, cropped]))
    }

    func testSelecting24MPRequiresAnAdvertisedNative24MPPhotoDimension() {
        let fortyEight = FormatDescriptor(index: 1, width: 1920, height: 1440, maxFPS: 30, maxPhotoPixels: 48_000_000,
            photoPixelCounts: [12_000_000, 48_000_000])
        let twentyFour = FormatDescriptor(index: 2, width: 4032, height: 3024, maxFPS: 30, maxPhotoPixels: 48_000_000,
            photoPixelCounts: [12_000_000, 5712 * 4284, 48_000_000])
        XCTAssertEqual(FormatChooser.underwaterPhotoFormat([photo, fortyEight, twentyFour], resolution: .mp24), twentyFour)
        XCTAssertTrue(needsPhysical(.photo, resolution: .mp24, formats: [photo, fortyEight]))
        XCTAssertFalse(needsPhysical(.photo, resolution: .mp24, formats: [photo, twentyFour]))
    }

    func testOpenGateSelectsFullHeightLog2AndNegotiatesFrameRate() {
        let sdr = FormatDescriptor(index: 0, width: 4032, height: 3024, maxFPS: 60)
        let log2 = FormatDescriptor(index: 1, width: 4224, height: 3024, maxFPS: 30,
            frameRateRanges: [24 ... 30], supportsAppleLog2: true)
        let rawOnly = FormatDescriptor(index: 2, width: 4224, height: 3024, maxFPS: 120,
            supportsAppleLog2: true, supportsVideoDataOutput: false)
        let croppedLog = FormatDescriptor(index: 3, width: 4224, height: 2240, maxFPS: 120, supportsAppleLog: true)
        XCTAssertEqual(UnderwaterProfile.openGateRates([sdr, log2, rawOnly, croppedLog], appleLog: true), [24, 25, 30])
        XCTAssertEqual(UnderwaterProfile.openGateChoice([sdr, log2, rawOnly, croppedLog], fps: 60, appleLog: true),
            VideoFormat(width: 4224, height: 3024, fps: 30, openGate: true))
        XCTAssertNil(UnderwaterProfile.openGateChoice([sdr, rawOnly, croppedLog], fps: 30, appleLog: true))
    }

    func testZoomDragFollowsTheHorizontalAxisInLandscape() {
        let travel = DeviceOrientation.landscapeLeft.rightwardTravel(dx: 4, dy: 145)
        XCTAssertEqual(UnderwaterProfile.draggedZoom(from: 1, travel: travel), 2)
        let opposite = DeviceOrientation.landscapeRight.rightwardTravel(dx: 4, dy: 145)
        XCTAssertEqual(UnderwaterProfile.draggedZoom(from: 1, travel: opposite), 0.5)
    }
}
