@testable import CameraCore
import XCTest

final class UnderwaterSettingsTests: XCTestCase {
    func testOpeningAfterAnOldLogOpenGateCrashKeepsLogAndOtherPreferences() {
        var settings = AppSettings()
        settings.underwaterRevision = 4
        settings.videoOpenGate = true
        settings.appleLogVideo = true
        settings.videoFPS = 25
        settings.videoBitrate = .mbps100
        settings.photoResolution = .mp24

        XCTAssertTrue(UnderwaterProfile.recoverLogOpenGate(&settings, interrupted: false))
        UnderwaterProfile.prepare(&settings)
        XCTAssertFalse(settings.videoOpenGate)
        XCTAssertTrue(settings.appleLogVideo)
        XCTAssertEqual(settings.videoFPS, 25)
        XCTAssertEqual(settings.videoBitrate, .mbps100)
        XCTAssertEqual(settings.photoResolution, .mp24)

        settings.videoOpenGate = true
        XCTAssertFalse(UnderwaterProfile.recoverLogOpenGate(&settings, interrupted: false))
        XCTAssertTrue(settings.videoOpenGate)
        XCTAssertTrue(UnderwaterProfile.recoverLogOpenGate(&settings, interrupted: true))
        XCTAssertFalse(settings.videoOpenGate)
    }

    func testInterruptedAttemptDoesNotDisableSDROpenGate() {
        var settings = AppSettings()
        UnderwaterProfile.prepare(&settings)
        settings.videoOpenGate = true
        settings.appleLogVideo = false
        XCTAssertFalse(UnderwaterProfile.recoverLogOpenGate(&settings, interrupted: true))
        XCTAssertTrue(settings.videoOpenGate)
    }

    func testUpgradingOldRWaterRemovesTheExposureLoopAndExpensiveDefaults() throws {
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"autoMotion":true,"motionHoldsShutter":true,"logETTR":1,"appleLogVideo":true,"capturesRAW":true}"#.utf8))
        UnderwaterProfile.prepare(&settings)
        XCTAssertFalse(settings.autoMotion)
        XCTAssertFalse(settings.motionHoldsShutter)
        XCTAssertEqual(settings.logETTR, 0)
        XCTAssertFalse(settings.appleLogVideo)
        XCTAssertFalse(settings.capturesRAW)
        XCTAssertEqual(settings.videoFormat, .hd1080p30)
        XCTAssertEqual(settings.selectedPresetID, "video-natural")
        XCTAssertFalse(settings.separateCameras, "use native virtual-camera handoffs instead of replacing inputs")
        XCTAssertEqual(settings.photoCaptureQuality, .balanced)
        XCTAssertEqual(settings.photoResolution, .mp12)
        XCTAssertTrue(settings.housingKeys)
        XCTAssertTrue(settings.volumeShutter)
        XCTAssertEqual(settings.grainLevel, .off)
        XCTAssertEqual(settings.halationLevel, .off)
    }

    func testQualityChoicesSurviveRestartAndExposureLoopCannotReturn() throws {
        var settings = AppSettings()
        UnderwaterProfile.prepare(&settings)
        settings.videoResolution = .uhd4K
        settings.videoFPS = 60
        settings.videoOpenGate = true
        settings.capturesRAW = true
        settings.photoResolution = .mp24
        settings.videoBitrate = .mbps100
        settings.photoCaptureQuality = .quality
        settings.appleLogVideo = true
        settings.instantGrade = false
        settings.selectedPresetID = "video-sanda"
        var loaded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        loaded.autoMotion = true
        UnderwaterProfile.prepare(&loaded)
        XCTAssertEqual(loaded.videoResolution, .uhd4K)
        XCTAssertEqual(loaded.videoFPS, 60)
        XCTAssertTrue(loaded.videoFormat.openGate)
        XCTAssertTrue(loaded.capturesRAW)
        XCTAssertEqual(loaded.rawFormat, .bayer)
        XCTAssertEqual(loaded.photoResolution, .mp24)
        XCTAssertEqual(loaded.videoBitrate, .mbps100)
        XCTAssertEqual(loaded.photoCaptureQuality, .quality, "native photo processing favors quality")
        XCTAssertTrue(loaded.appleLogVideo)
        XCTAssertFalse(loaded.instantGrade)
        XCTAssertFalse(loaded.autoMotion)
        XCTAssertEqual(loaded.selectedPresetID, "video-sanda")
    }

    func testTheCatalogueHasOnlyTheSevenRequestedLooksWithoutEffects() {
        let presets = UnderwaterProfile.presets
        XCTAssertEqual(presets.map(\.name), ["Natural", "Clear", "JaneSu", "Velvet", "Solstice", "Film 03", "Sanda"])
        XCTAssertEqual(Set(presets.map(\.id)).count, 7)
        for preset in presets {
            XCTAssertEqual(preset.adjustments, .neutral)
            XCTAssertEqual(preset.grain, 0)
            XCTAssertEqual(preset.halation, 0)
            XCTAssertTrue(preset.overlays.isEmpty)
        }
    }

    func testUnavailableFPSChoosesALowerSupportedRateAndKeepsPALRates() {
        XCTAssertEqual(UnderwaterProfile.supportedFPS(120, available: [24, 25, 30, 50, 60]), 60)
        XCTAssertEqual(UnderwaterProfile.supportedFPS(25, available: [24, 25, 30]), 25)
        XCTAssertEqual(UnderwaterProfile.supportedFPS(20, available: [24, 30]), 24)
    }

    func testMaximumPhotoResolutionDoesNotRequestTheBinnedSpeedPath() {
        var settings = AppSettings()
        UnderwaterProfile.prepare(&settings)
        settings.photoResolution = .mp48
        settings.photoCaptureQuality = .speed
        UnderwaterProfile.prepare(&settings)
        XCTAssertEqual(UnderwaterProfile.photoQuality(for: settings), .quality)
        settings.photoResolution = .mp24
        XCTAssertEqual(UnderwaterProfile.photoQuality(for: settings), .quality)
        settings.photoResolution = .mp12
        XCTAssertEqual(UnderwaterProfile.photoQuality(for: settings), .speed)
    }

    func testProRAWSelectionSurvivesSettingsPreparationAndUsesOnlyRAWResolutions() throws {
        var settings = AppSettings()
        settings.underwaterRevision = 5
        settings.capturesRAW = true
        settings.photoResolution = .mp48
        UnderwaterProfile.prepare(&settings)
        XCTAssertEqual(UnderwaterPhotoFormat(settings: settings), .bayer)
        XCTAssertEqual(UnderwaterProfile.photoResolution(for: settings), .mp12)

        UnderwaterPhotoFormat.proRAW.select(in: &settings)
        var restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        UnderwaterProfile.prepare(&restored)
        XCTAssertEqual(UnderwaterPhotoFormat(settings: restored), .proRAW)
        XCTAssertEqual(UnderwaterProfile.photoResolution(for: restored), .mp48)
        restored.photoResolution = .mp24
        XCTAssertEqual(UnderwaterProfile.photoResolution(for: restored), .mp12)
        UnderwaterPhotoFormat.heif.select(in: &restored)
        XCTAssertEqual(UnderwaterProfile.photoResolution(for: restored), .mp24)
    }
}

final class CaptureIntentQueueTests: XCTestCase {
    func testOneShutterPressSurvivesWaitingForHardware() {
        var queue = CaptureIntentQueue()
        queue.requestShutter()
        queue.requestShutter()
        XCTAssertNil(queue.next(mode: .photo, phase: .idle, capturing: false, shutterReady: false))
        XCTAssertEqual(queue.next(mode: .photo, phase: .idle, capturing: false), .shutter)
        XCTAssertNil(queue.next(mode: .photo, phase: .idle, capturing: false))
    }

    func testModeThenShutterWaitsForReconfigurationAndFiresOnlyOnce() {
        var queue = CaptureIntentQueue()
        queue.requestMode(.video)
        XCTAssertEqual(queue.next(mode: .photo, phase: .idle, capturing: false), .switchMode(.video))
        queue.requestShutter()
        queue.requestShutter()
        XCTAssertNil(queue.next(mode: .video, phase: .reconfiguringMode, capturing: false))
        XCTAssertEqual(queue.next(mode: .video, phase: .idle, capturing: false), .shutter)
        XCTAssertNil(queue.next(mode: .video, phase: .idle, capturing: false))
    }

    func testRapidModeKeysUseTheLastChoiceAndDoNotCaptureInTheWrongMode() {
        var queue = CaptureIntentQueue()
        queue.requestMode(.video)
        queue.requestShutter()
        queue.requestMode(.photo)
        queue.requestShutter()
        XCTAssertNil(queue.next(mode: .video, phase: .reconfiguringMode, capturing: false))
        XCTAssertEqual(queue.next(mode: .video, phase: .idle, capturing: false), .switchMode(.photo))
        XCTAssertEqual(queue.next(mode: .photo, phase: .idle, capturing: false), .shutter)
    }

    func testPhotoKeyStopsVideoThenSwitchesAfterTheFileFinishes() {
        var queue = CaptureIntentQueue()
        queue.requestMode(.photo)
        XCTAssertEqual(queue.next(mode: .video, phase: .videoRecording, capturing: false), .stopRecording)
        XCTAssertNil(queue.next(mode: .video, phase: .finishingRecording, capturing: false))
        XCTAssertEqual(queue.next(mode: .video, phase: .idle, capturing: false), .switchMode(.photo))
        XCTAssertNil(queue.next(mode: .photo, phase: .idle, capturing: false))
    }

    func testPhotoInFlightFinishesBeforeChangingMode() {
        var queue = CaptureIntentQueue()
        queue.requestMode(.video)
        XCTAssertNil(queue.next(mode: .photo, phase: .idle, capturing: true))
        XCTAssertEqual(queue.next(mode: .photo, phase: .idle, capturing: false), .switchMode(.video))
    }

    func testGoingToTheBackgroundClearsQueuedButtons() {
        var queue = CaptureIntentQueue()
        queue.requestMode(.video)
        queue.requestShutter()
        queue.clear()
        XCTAssertNil(queue.next(mode: .photo, phase: .idle, capturing: false))
    }
}

final class UnderwaterRGBClippingTests: XCTestCase {
    func testRedCanReachTheSignalLimitBeforeGreenAndBlue() {
        var samples = RGBClipping.Samples()
        let rgb = RGBClipping.Matrix.bt709.rgb(luma: 0.65, cb: -0.1, cr: 0.25)
        for _ in 0..<20 { samples.add(rgb) }
        XCTAssertEqual(samples.clipped, .red)
    }

    func testAnIsolatedBrightSampleDoesNotRaiseAWarning() {
        var samples = RGBClipping.Samples()
        for _ in 0..<431 { samples.add(SIMD3(repeating: 0.8)) }
        samples.add(SIMD3(repeating: 1))
        XCTAssertTrue(samples.clipped.isEmpty)
    }

    func testRawExposureChoiceSurvivesIndexReload() throws {
        var record = CaptureRecord(kind: .photo, presetID: UnderwaterProfile.originalPreset.id,
            hasRAW: true, rawExposureOffset: 1.5)
        record.prefersNativeRAWExposure = true
        let decoded = try JSONDecoder().decode(CaptureRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.prefersNativeRAWExposure, true)
        XCTAssertEqual(decoded.rawExposureOffset, 1.5)
    }

    func testPhotoEditKeepsTheDNGFormatAndRemembersTheDevelopmentRecipe() throws {
        var record = CaptureRecord(kind: .photo, presetID: "video-natural", evPushPull: 0.6, hasRAW: true)
        let legacy = try JSONDecoder().decode(CaptureRecord.self, from: JSONEncoder().encode(record))
        XCTAssertNil(legacy.underwaterPhotoEdit)
        XCTAssertNil(legacy.capturedRAWFormat)
        record.capturedRAWFormat = .proRAW
        record.underwaterPhotoEdit = UnderwaterPhotoEdit(development: .neutralRAW, filterAmount: 0.35)
        let reopened = try JSONDecoder().decode(CaptureRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(reopened, record)
    }
}

final class UnderwaterRecordingTests: XCTestCase {
    func testOldLiveLUTChoiceDoesNotReturnAfterUpdatingTheApp() {
        var settings = AppSettings()
        settings.underwaterRevision = 1
        settings.instantGrade = true
        settings.selectedPresetID = "preset-10"
        settings.videoStabilization = .cinematic
        UnderwaterProfile.prepare(&settings)
        XCTAssertFalse(settings.instantGrade, "camera recording never inherits a preview/editor LUT")
        XCTAssertEqual(settings.selectedPresetID, "preset-10", "editor preference can remain")
        XCTAssertEqual(settings.videoStabilization, .cinematic, "do not silently remove Cinematic")
        XCTAssertEqual(UnderwaterProfile.originalPreset.adjustments, .neutral)
        XCTAssertEqual(UnderwaterProfile.originalPreset.grain, 0)
        XCTAssertEqual(UnderwaterProfile.originalPreset.halation, 0)
    }

    func testHousingZoomMovesGentlyAndHoldingStaysWithinBounds() {
        var zoom = 1.0
        for _ in 0 ..< 30 {
            let next = HousingRemote.zoom(zoom, .zoomIn, factor: HousingRemote.holdFactor, range: 0.5 ... 10)
            XCTAssertLessThan(next / zoom, 1.025)
            zoom = next
        }
        XCTAssertLessThan(zoom, 2, "one second of holding no longer jumps several times over")
        for _ in 0 ..< 1000 { zoom = HousingRemote.zoom(zoom, .zoomOut, factor: HousingRemote.holdFactor, range: 0.5 ... 10) }
        XCTAssertEqual(zoom, 0.5)
    }
    func testHoldingTheVolumeShutterCannotStartAndStopManyClips() {
        var gate = HousingRemote.VolumePressGate()
        XCTAssertTrue(gate.accept(at: 10))
        for time in stride(from: 10.5, through: 12, by: 0.1) {
            XCTAssertFalse(gate.accept(at: time))
        }
        XCTAssertTrue(gate.accept(at: 13), "a new press after release works again")
    }

    func testBitrateUsesActualResolutionAndFPSAndExplicitChoicesAreHonoured() {
        XCTAssertEqual(VideoBitrate.automatic.bitsPerSecond(width: 1920, height: 1080, fps: 30), 7_464_960)
        XCTAssertEqual(VideoBitrate.automatic.bitsPerSecond(width: 3840, height: 2160, fps: 60), 59_719_680)
        for bitrate in VideoBitrate.allCases where bitrate != .automatic {
            XCTAssertEqual(bitrate.bitsPerSecond(width: 1080, height: 1920, fps: 30), bitrate.rawValue * 1_000_000)
            XCTAssertEqual(bitrate.bitsPerSecond(width: 2160, height: 3840, fps: 120), bitrate.rawValue * 1_000_000)
        }
    }

    func testLegacyRecordingSettingsKeepAutomaticBitrate() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded.videoBitrate, .automatic)
        XCTAssertEqual(decoded.photoCaptureQuality, .balanced)
    }

    func testAdvertisedFPSRespectsGapsAndLogSupport() {
        let formats = [
            FormatDescriptor(index: 0, width: 1920, height: 1080, maxFPS: 60, supportsAppleLog: true, frameRateRanges: [24 ... 30, 60 ... 60]),
            FormatDescriptor(index: 1, width: 1920, height: 1080, maxFPS: 120, frameRateRanges: [120 ... 120]),
        ]
        let candidates = [24, 25, 30, 50, 60, 120]
        XCTAssertEqual(FormatChooser.frameRates(formats, width: 1920, candidates: candidates), [24, 25, 30, 60, 120])
        XCTAssertEqual(FormatChooser.frameRates(formats, width: 1920, candidates: candidates, appleLog: true), [24, 25, 30, 60])
        XCTAssertNil(FormatChooser.videoFormat(formats, width: 1920, fps: 50, appleLog: false, photo: nil))
        XCTAssertTrue(FormatChooser.frameRates(formats, width: 3840).isEmpty)
    }

    func testFastProfileReusesThePhotoStreamForVideo() throws {
        let photo = FormatDescriptor(index: 1, width: 1920, height: 1440, maxFPS: 60, maxPhotoPixels: 12_000_000)
        let choice = try XCTUnwrap(FormatChooser.videoFormat([photo], width: 1920, fps: 30, appleLog: false, photo: photo))
        XCTAssertEqual(choice.format.index, photo.index)
        XCTAssertTrue(choice.sharedWithPhoto)
        XCTAssertFalse(choice.appleLog)
    }
}

final class UnderwaterLUTTests: XCTestCase {
    private var bundled: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("RWater/Resources/LUTs", isDirectory: true)
    }

    func testAllSevenLooksShipWorkingPhotoSDRAndLogLUTs() throws {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let library = try PresetLibrary(storageDirectory: storage, bundledLUTDirectory: bundled)
        for preset in UnderwaterProfile.presets {
            for slot in LUTSlot.allCases {
                let lut = try XCTUnwrap(try library.loadLUT(for: preset.id, slot: slot), "Missing \(preset.name) \(slot)")
                let sample = lut.apply(r: 0.3, g: 0.5, b: 0.7)
                XCTAssertTrue(sample.r.isFinite && sample.g.isFinite && sample.b.isFinite)
                XCTAssertTrue((0 ... 1).contains(sample.r))
                XCTAssertTrue((0 ... 1).contains(sample.g))
                XCTAssertTrue((0 ... 1).contains(sample.b))
            }
        }
        let files = try FileManager.default.contentsOfDirectory(at: bundled, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.allSatisfy { file in UnderwaterProfile.looks.contains { file.lastPathComponent.hasPrefix($0.id + ".") } })
    }

    func testSDRAdaptationOfNeutralLogPreservesMidtoneBrightness() {
        let neutral = AppleLog.forRec709(AppleLog.neutralRec709LUT())
        for level: Float in [0.15, 0.3, 0.5, 0.7] {
            let out = neutral.apply(r: level, g: level, b: level)
            XCTAssertEqual(out.r, level, accuracy: 0.02)
            XCTAssertEqual(out.g, level, accuracy: 0.02)
            XCTAssertEqual(out.b, level, accuracy: 0.02)
        }
    }
}
