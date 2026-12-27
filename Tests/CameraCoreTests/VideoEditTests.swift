import XCTest
@testable import CameraCore

final class VideoEditTests: XCTestCase {
    func testImportRequiresExplicitAppleLogTransfer() {
        typealias Profile = AppSettings.VideoProfile
        XCTAssertEqual(Profile.imported(transfers: ["Apple_Log"], primaries: ["ITU_R_2020"]), .log)
        XCTAssertEqual(Profile.imported(transfers: ["Apple Log", "Apple_Log_2"], primaries: []), .log2)
        XCTAssertEqual(Profile.imported(transfers: ["AppleLog"], primaries: ["Apple Wide Gamut"]), .log2)
        for tag in ["", "ITU_R_2100_HLG", "SMPTE_ST_2084_PQ", "ITU_R_709_2", "AppleLog3"] {
            XCTAssertEqual(Profile.imported(transfers: [tag], primaries: ["ITU_R_2020"]), .standard)
        }
    }

    func testFixImportedSourceWithoutBakingItIntoPreset() throws {
        let preset = PresetCatalog.defaults()[0]
        var record = CaptureRecord(kind: .video, presetID: preset.id)
        XCTAssertEqual(record.videoInput, .standard)
        for input in [AppSettings.VideoProfile.log2, .log, .standard] {
            var edit = PhotoEdit(record: record, preset: preset)
            edit.videoInput = input
            XCTAssertEqual(edit.effective(bypassing: [.look]).videoInput, input)
            edit.write(to: &record, using: preset)
            let saved = try JSONDecoder().decode(CaptureRecord.self, from: JSONEncoder().encode(record))
            XCTAssertEqual(saved.logVersion2, input == .log2)
            XCTAssertEqual(saved.logVideo, input != .standard)
            XCTAssertEqual(PhotoEdit(record: saved, preset: preset).videoInput, input)
        }
    }

    func testTrimBoundsKeepAtLeastTwoFramesWhenPossible() {
        var trim = VideoTrim()
        trim.start = 0.25
        trim.end = 0.75
        XCTAssertEqual(trim.bounds(seconds: 8, fps: 24), 2...6)
        trim.start = 1.5
        trim.end = -1
        XCTAssertEqual(trim.bounds(seconds: 8, fps: 10), 7.8...8)
        XCTAssertEqual(trim.bounds(seconds: 0.05, fps: 30), 0...0.05)
        XCTAssertEqual(trim.bounds(seconds: .nan, fps: 30), 0...0)
    }

    func testDisplayPanMapsToStoredPixelsAcrossRotation() {
        var crop = PhotoCrop()
        crop.scale = 2
        crop.x = 1
        crop.y = -1
        for (i, xy) in [(960,0), (0,0), (0,540), (960,540)].enumerated() {
            crop.clockwise = i
            let framing = VideoFraming(width: 1920, height: 1080, sourceTurns: -4, crop: crop)
            XCTAssertEqual(framing.rect, CropRect(x: xy.0, y: xy.1, width: 960, height: 540))
            XCTAssertEqual(framing.turns, i)
        }
        XCTAssertEqual(VideoFraming(width: 1920, height: 1080, sourceTurns: 1, crop: crop).turns, 0)
    }

    func testReopeningLog2KeepsTrimColourAndTextureWithoutChangingSource() throws {
        let preset = PresetCatalog.defaults()[0]
        var record = CaptureRecord(kind: .video, presetID: preset.id, logVideo: true, logVersion2: true)
        var edit = PhotoEdit(record: record, preset: preset)
        edit.trim.start = 0.1
        edit.trim.end = 0.75
        edit.grade.variance = -0.85
        edit.grade.contrast = 0.33
        edit.bloom = 0.6
        edit.texture.halationOn = false
        edit.crop.clockwise = 1
        edit.write(to: &record, using: preset)
        let saved = try JSONDecoder().decode(CaptureRecord.self, from: JSONEncoder().encode(record))
        XCTAssertTrue(saved.logVideo && saved.logVersion2)
        XCTAssertEqual(saved.id, record.id)
        XCTAssertEqual(PhotoEdit(record: saved, preset: preset), edit)
        let resolved = edit.applying(to: preset)
        XCTAssertEqual(resolved.adjustments.bloom, 0.6)
        XCTAssertEqual(resolved.halation, 0)
    }

    func testRawZoomPersistsAsReversibleCrop() throws {
        let preset = PresetCatalog.defaults()[0]
        for (scale, width) in [(1.2, 3360), (2.0, 2016)] {
            var record = CaptureRecord(kind: .photo, presetID: preset.id, hasRAW: true)
            record.crop.scale = scale
            var edit = PhotoEdit(record: record, preset: preset)
            edit.write(to: &record, using: preset)
            let saved = try JSONDecoder().decode(CaptureRecord.self, from: JSONEncoder().encode(record))
            XCTAssertTrue(saved.hasRAW)
            XCTAssertNil(saved.videoTrim)
            XCTAssertEqual(saved.crop.rect(width: 4032, height: 3024).width, width)
            edit.crop = PhotoCrop()
            XCTAssertEqual(edit.crop.rect(width: 4032, height: 3024).width, 4032)
        }
    }

    func testVarianceCollectsAndSeparatesMutedHuesWhilePreservingLightness() {
        var grade = EditorGrade()
        func hue(_ degrees: Double) -> Double {
            let h = degrees * .pi / 180
            let lab = grade.adjust(SIMD3(0.6, 0.03 * cos(h), 0.03 * sin(h)))
            XCTAssertEqual(lab.x, 0.6, accuracy: 1e-8)
            XCTAssertEqual(hypot(lab.y, lab.z), 0.03, accuracy: 1e-8)
            return atan2(lab.z, lab.y) * 180 / .pi
        }
        grade.variance = -1
        XCTAssertEqual(hue(135), 145, accuracy: 1.2)
        XCTAssertEqual(hue(155), 145, accuracy: 1.2)
        XCTAssertEqual(hue(40), 40, accuracy: 1)
        grade.variance = 1
        XCTAssertGreaterThan(hue(155) - hue(135), 45)
        XCTAssertEqual(grade.adjust(SIMD3(0.6, 0, 0)), SIMD3(0.6, 0, 0))
    }

    @MainActor
    func testPreviewFinishesActiveFrameThenRendersLatestChange() async {
        let queue = PreviewQueue()
        var frames: [Int] = []
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.submit {
                queue.submit { frames.append(2) }
                await Task.yield()
                queue.submit { frames.append(3); done.resume() }
                if !Task.isCancelled { frames.append(1) }
            }
        }
        XCTAssertEqual(frames, [1, 3])
        queue.cancel()
    }

    func testRevisionSixUpgradesWithoutBaseLooksAndKeepsUserChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var old = PresetCatalog.defaults().filter { $0.id != PresetCatalog.neutralID }
        old[0].grain = 0
        old[0].halation = 0
        old[0].adjustments.bloom = 0.55
        old.append(Preset(id: "video-base-sdr", name: "Base SDR", accentIndex: 12))
        old.append(Preset(id: "video-base-hdr", name: "Base HDR", accentIndex: 13))
        let custom = Preset(id: "custom-user", name: "Mine", accentIndex: 3)
        old.append(custom)
        try JSONEncoder().encode(old).write(to: dir.appendingPathComponent("presets.json"))
        try Data("6".utf8).write(to: dir.appendingPathComponent("catalog-revision"))
        for _ in 0..<2 {
            let library = try PresetLibrary(storageDirectory: dir)
            XCTAssertEqual(library.presets.count, 38 + 1)
            XCTAssertEqual(library.presets.first, old.first)
            XCTAssertEqual(library.presets.last, custom)
            XCTAssertFalse(library.presets.contains { $0.id.hasPrefix("video-base-") })
            let arri = try XCTUnwrap(library.presets.firstIndex { $0.id == ArriLook.presetID })
            let neutral = library.presets[arri + 1]
            XCTAssertEqual(neutral.id, PresetCatalog.neutralID)
            XCTAssertEqual(neutral.grain, 0)
            XCTAssertEqual(neutral.halation, 0)
            XCTAssertEqual(neutral.adjustments, .neutral)
        }
    }
}
