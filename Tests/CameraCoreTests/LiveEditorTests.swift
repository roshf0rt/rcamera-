import XCTest
@testable import CameraCore

final class LiveEditorTests: XCTestCase {
    func testHoldBypassesOnlyTheRequestedGroupWithoutChangingStoredValues() {
        var edit = PhotoEdit()
        edit.exposure = 1.5
        edit.grade.contrast = 0.4
        edit.grade.pivot = 0.25
        edit.grade.shadows = 0.6
        edit.grade.highlights = 0.1
        edit.grade.blackPoint = -0.3
        edit.legacyShadows = 0.6
        edit.grade.saturation = 1.2
        edit.grade.variance = -0.7
        edit.crossover = 0.8
        edit.texture.grainOverride = 0.8
        edit.texture.halationOverride = 0.6
        edit.bloom = 0.7
        edit.crop.scale = 1.7
        edit.crop.clockwise = 1
        edit.strength = 0.65
        edit.trim.start = 0.1
        edit.disabled = [.highlights, .audio]
        let original = edit
        let color = edit.effective(bypassing: EditEffect.color)
        XCTAssertEqual(color.crossover, 0)
        XCTAssertEqual(color.grade.saturation, 1)
        XCTAssertEqual(color.grade.variance, 0)
        XCTAssertEqual(color.grade.highlights, 0)
        XCTAssertEqual(color.exposure, 1.5)
        XCTAssertEqual(color.texture, edit.texture)
        XCTAssertEqual(color.crop, edit.crop)
        let light = edit.effective(bypassing: EditEffect.light)
        XCTAssertEqual(light.grade.pivot, 0.5)
        XCTAssertEqual(light.grade.lightness(0.47), 0.47, accuracy: 1e-8)
        XCTAssertEqual(light.exposure, 0)
        XCTAssertEqual(light.legacyShadows, 0)
        XCTAssertEqual(light.grade.variance, -0.7)
        let texture = edit.effective(bypassing: EditEffect.texture).applying(to: PresetCatalog.defaults()[0])
        XCTAssertEqual(texture.grain, 0)
        XCTAssertEqual(texture.halation, 0)
        XCTAssertEqual(texture.adjustments.bloom, 0)
        XCTAssertEqual(edit.effective(bypassing: [.crop]).crop, PhotoCrop())
        XCTAssertEqual(edit.effective(bypassing: [.look]).strength, 0)
        XCTAssertEqual(edit.effective(bypassing: [.trim]).trim, VideoTrim())
        XCTAssertEqual(edit, original)
        XCTAssertEqual(edit.effective().grade.variance, -0.7)
        XCTAssertEqual(edit.effective().disabled, [.audio])
    }

    func testIndependentSwitchesPersistAndUndoWithoutErasingTheEdit() throws {
        let preset = PresetCatalog.defaults()[0]
        var record = CaptureRecord(kind: .video, presetID: preset.id)
        var edit = PhotoEdit(record: record, preset: preset)
        edit.exposure = -1.5
        edit.grade.variance = 1
        edit.grade.saturation = 0.5
        edit.crop.scale = 2
        edit.trim.end = 0.4
        edit.bloom = 0.82
        edit.texture.grainOverride = 0.54
        var history = EditHistory<PhotoEdit>()
        let before = edit
        edit.disabled = [.exposure, .variance, .crop, .audio, .trim, .grain, .bloom]
        history.record(from: before, to: edit)
        edit.write(to: &record, using: preset)
        let saved = try JSONDecoder().decode(CaptureRecord.self, from: JSONEncoder().encode(record))
        let reopened = PhotoEdit(record: saved, preset: preset)
        XCTAssertEqual(reopened, edit)
        XCTAssertEqual(reopened.effective().bloom, 0)
        XCTAssertEqual(reopened.effective().texture.grainOverride, 0)
        XCTAssertEqual(reopened.effective().exposure, 0)
        XCTAssertEqual(reopened.effective().grade.saturation, 0.5)
        XCTAssertEqual(reopened.effective().grade.variance, 0)
        XCTAssertEqual(reopened.effective().trim.end, 1)
        XCTAssertEqual(reopened.effective().crop.scale, 1)
        XCTAssertEqual(history.undo(reopened), before)
        XCTAssertEqual(history.redo(before), reopened)
    }

    func testTrimSnapsToSourceFramesAndDoesNotCrossOtherHandle() {
        for rate in [24.0, 29.97, 60, 120] {
            var trim = VideoTrim()
            trim.move(start: true, to: 1.235, duration: 10, fps: rate)
            let first = trim.start * 10
            XCTAssertEqual(first * rate, (1.235 * rate).rounded(), accuracy: 0.00001)
            trim.move(start: true, to: first + 1 / rate, duration: 10, fps: rate)
            XCTAssertEqual(trim.start * 10 - first, 1 / rate, accuracy: 0.00001)
            trim.move(start: false, to: -10, duration: 10, fps: rate)
            XCTAssertGreaterThanOrEqual((trim.end - trim.start) * 10, 0.099999)
            trim.move(start: false, to: 12, duration: 10, fps: rate)
            XCTAssertEqual(trim.end, 1)
            trim.move(start: true, to: -10, duration: 10, fps: rate)
            XCTAssertEqual(trim.start, 0)
        }
    }

    func testVeryShortAndInvalidTrimInputsStayPlayable() {
        var trim = VideoTrim()
        trim.move(start: true, to: 0.02, duration: 0.04, fps: 24)
        trim.move(start: false, to: 0.03, duration: 0.04, fps: 24)
        trim.move(start: false, to: 1, duration: 0, fps: 0)
        trim.move(start: true, to: .nan, duration: 10, fps: 30)
        XCTAssertEqual(trim, VideoTrim())
    }

    func testPartialMonoLookStillRespondsToVariance() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Resources/LUTs/video-chromadark.video.lut")
        let lut = try LUT3D.parse(data: Data(contentsOf: root), fileExtension: "lut")
        var minus = LookAdjustments.neutral
        minus.editor.variance = -1
        minus.filmStrength = 0.44
        var plus = minus
        plus.editor.variance = 1
        let colors = ColourChart.patches.dropFirst().flatMap { $0 }
        let visible = colors.filter { color in
            let diff = ColourChart.grade(color, look: plus, lut: lut) - ColourChart.grade(color, look: minus, lut: lut)
            return max(abs(diff.x), abs(diff.y), abs(diff.z)) * 255 > 5
        }
        XCTAssertGreaterThan(visible.count, colors.count / 2)
    }
}
