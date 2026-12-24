import CameraCore
import XCTest

final class RecordingAndGradeTests: XCTestCase {
    func testSevenCurvesAreMonotoneAndPreserveChroma() {
        let color = SIMD3<Double>(0.81, 0.72, 0.48)
        let curves = HighlightCurve.allCases
        let results = curves.map { $0.apply(color) }
        XCTAssertEqual(Set(results).count, 7)
        XCTAssertEqual(results.map(\.x), results.map(\.x).sorted())
        for curve in curves {
            var previous = 0.0
            for index in 0...1000 {
                let grey = Double(index) / 1000
                let result = curve.apply(SIMD3(repeating: grey))
                XCTAssertGreaterThanOrEqual(result.x, previous)
                XCTAssertLessThanOrEqual(result.x, 1)
                if grey <= 0.35 { XCTAssertEqual(result.x, grey, accuracy: 1e-12) }
                previous = result.x
            }
            for input in [color, SIMD3(1, 0.7, 0.1), SIMD3(0, 0.95, 0.8)] {
                let out = curve.apply(input)
                XCTAssertEqual(out.x - out.y, input.x - input.y, accuracy: 1e-12)
                XCTAssertEqual(out.y - out.z, input.y - input.z, accuracy: 1e-12)
                XCTAssertGreaterThanOrEqual(out.min(), 0)
                XCTAssertLessThanOrEqual(out.max(), 1)
            }
        }
    }

    func testCurveRunsAfterLUTAndRoundTrips() throws {
        var adjustment = try JSONDecoder().decode(LookAdjustments.self, from: Data("{}".utf8))
        XCTAssertEqual(adjustment.highlightCurve, .neutral)
        adjustment.highlightCurve = .deep
        let lut = try LUT3D(size: 2, rgba: Array(repeating: 0.75, count: 32))
        let out = ColourChart.grade(.zero, look: adjustment, lut: lut)
        XCTAssertEqual(out, HighlightCurve.deep.apply(SIMD3(repeating: 0.75)))
        let data = try JSONEncoder().encode(adjustment)
        XCTAssertEqual(try JSONDecoder().decode(LookAdjustments.self, from: data), adjustment)
    }

    func testOldCatalogueDropsRetiredEntriesAndPreservesCustomEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let custom = Preset(id: "custom-mine", name: "Mine", grain: 0.25, accentIndex: 2)
        var old = [custom] + PresetCatalog.defaults()
        old[1].isHidden = true
        for id in ["video-ivakin-skin", "video-ivakin-j200", "film-vs2", "video-base-sdr", "video-base-hdr"] {
            old.append(Preset(id: id, name: "Retired", accentIndex: 7))
        }
        try JSONEncoder().encode(old).write(to: dir.appendingPathComponent("presets.json"))
        try Data("5".utf8).write(to: dir.appendingPathComponent("catalog-revision"))
        let library = try PresetLibrary(storageDirectory: dir)
        XCTAssertEqual(library.presets.count, 39)
        XCTAssertEqual(library.presets.first, custom)
        XCTAssertTrue(library.presets[1].isHidden)
        XCTAssertEqual(Set(library.presets.dropFirst().map(\.accentIndex)).count, 38)
        var preset = try XCTUnwrap(library.preset(id: "video-anji"))
        preset.adjustments.highlightCurve = .bright
        try library.update(preset)
        let reopened = try PresetLibrary(storageDirectory: dir)
        XCTAssertEqual(reopened.presets, library.presets)
        XCTAssertEqual(reopened.preset(id: preset.id)?.adjustments.highlightCurve, .bright)
    }

    func testLog2PrefersCompatibleFormatThenFallsBackAtHigherRates() {
        let formats = [
            FormatDescriptor(index: 0, width: 3840, height: 2160, maxFPS: 60, supportsAppleLog: true),
            FormatDescriptor(index: 1, width: 3840, height: 2160, maxFPS: 60, supportsAppleLog2: true, frameRateRanges: [24...30]),
            FormatDescriptor(index: 2, width: 3840, height: 2160, maxFPS: 120),
        ]
        func choose(_ fps: Int, log2: Bool) -> Int? {
            FormatChooser.videoFormat(formats, width: 3840, fps: fps, appleLog: true, photo: nil, appleLog2: log2)?.format.index
        }
        XCTAssertEqual(choose(30, log2: true), 1)
        XCTAssertEqual(choose(30, log2: false), 0)
        XCTAssertEqual(choose(60, log2: true), 0)
        XCTAssertEqual(choose(120, log2: true), 2)
        XCTAssertNil(choose(240, log2: true))
    }

    func testRecordingChoicesAreIndependentOfThePreset() throws {
        for profile in AppSettings.VideoProfile.allCases {
            for rate in VideoBitrate.allCases {
                var settings = AppSettings()
                settings.videoProfile = profile
                settings.videoBitrate = rate
                settings.selectedPresetID = "video-anji"
                settings.videoFPS = 50
                let json = try JSONEncoder().encode(settings)
                let decoded = try JSONDecoder().decode(AppSettings.self, from: json)
                XCTAssertEqual(decoded.videoProfile, profile)
                XCTAssertEqual(decoded.videoFPS, 50)
                let bps = decoded.videoBitrate.bitsPerSecond(width: 1920, height: 1080, fps: 50)
                XCTAssertEqual(bps, rate == .automatic ? 12_441_600 : rate.rawValue * 1_000_000)
            }
        }
    }

    func testRatesMatchTheLensAndResolution() {
        XCTAssertEqual(FormatChooser.supportedFPS(120, available: [60, 24, 30]), 60)
        XCTAssertEqual(FormatChooser.supportedFPS(25, available: [30, 60]), 30)
        XCTAssertEqual(FormatChooser.supportedFPS(50, available: []), 50)
    }

    func testInvalidCubeExponentIsRejected() {
        for exponent in ["999999999999999999999999", "99"] {
            let data = Data(("LUT_3D_SIZE 2\n" + String(repeating: "1e" + exponent + " 0 0\n", count: 8)).utf8)
            XCTAssertThrowsError(try LUT3D.parse(data: data, fileExtension: "cube"))
        }
    }

    func testNativeZoomDoesNotRestartRecording() throws {
        var state = CameraStateMachine(configuration: CameraConfiguration(mode: .video, format: .hd1080p30, lens: .wide))
        _ = try state.handle(.startRecordingTap)
        _ = try state.handle(.videoRecordingDidStart)
        for lens in [LensID.telephoto, .wide, .ultraWide] {
            XCTAssertEqual(try state.handle(.updateZoomLens(lens)), [])
            XCTAssertEqual(state.phase, .videoRecording)
            XCTAssertEqual(state.configuration.lens, lens)
        }
        XCTAssertThrowsError(try state.handle(.updateZoomLens(.front)))
        XCTAssertEqual(try state.handle(.stopRecordingTap), [.stopVideoRecording])
    }
}
