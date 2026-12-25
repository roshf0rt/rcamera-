@testable import CameraCore
import XCTest

final class PhotoEditTests: XCTestCase {
    func testGroupTogglePreservesValuesAndOtherGroups() {
        var edit = PhotoEdit()
        edit.exposure = 1.25
        edit.disabled = [.variance]
        let original = edit
        edit.toggleGroup(EditEffect.light)
        XCTAssertEqual(edit.effective().exposure, 0)
        XCTAssertEqual(edit.exposure, 1.25)
        XCTAssertTrue(edit.disabled.contains(.variance))
        var preview = edit
        preview.toggleGroup(EditEffect.light)
        XCTAssertEqual(preview, original)
        XCTAssertTrue(EditEffect.light.isSubset(of: edit.disabled))
        edit.toggleGroup(EditEffect.light)
        XCTAssertEqual(edit, original)
    }

    func testNeutralEditorDoesNotChangeEarlierLooks() throws {
        let older = try JSONDecoder().decode(LookAdjustments.self, from: Data(#"{"saturation":1.25,"contrast":1.2}"#.utf8))
        XCTAssertEqual(older.saturation, 1.25)
        XCTAssertTrue(older.editor.isNeutral)
        for sample in ColourChart.patches.joined() {
            XCTAssertEqual(older.editor.apply(sample), sample)
        }
    }

    func testSCurveHasStableEndpointsPivotAndNoReversals() {
        var grade = EditorGrade()
        for pivot in [0.05, 0.35, 0.50, 0.95] {
            grade.pivot = pivot
            for contrast in [-1.0, -0.5, 0, 0.49, 1] {
                grade.contrast = contrast
                XCTAssertEqual(grade.lightness(0), 0, accuracy: 1e-10)
                XCTAssertEqual(grade.lightness(1), 1, accuracy: 1e-10)
                XCTAssertEqual(grade.lightness(pivot), pivot, accuracy: 1e-10)
                var previous = -1.0
                for i in 0...256 {
                    let y = grade.lightness(Double(i) / 256)
                    XCTAssertGreaterThan(y, previous)
                    previous = y
                }
            }
        }
        grade.pivot = 0.35
        XCTAssertLessThan(grade.lightness(0.18), 0.18)
        XCTAssertGreaterThan(grade.lightness(0.6), 0.6)
    }

    func testContrastPreservesInGamutChromaAndHue() {
        var grade = EditorGrade()
        grade.contrast = 0.49
        grade.pivot = 0.35
        for input in [SIMD3(0.5, 0.42, 0.4), SIMD3(0.14, 0.17, 0.22), SIMD3(0.23, 0.58, 0.41)] {
            let from = EditorGrade.lab(input)
            let to = EditorGrade.lab(grade.apply(input))
            XCTAssertGreaterThan(abs(from.x - to.x), 0.01)
            XCTAssertEqual(from.y, to.y, accuracy: 0.000001)
            XCTAssertEqual(from.z, to.z, accuracy: 0.000001)
        }
    }

    func testVarianceMovesHuesTowardsOrAwayFromGreenAndProtectsOrange() {
        func shifted(_ degrees: Double, _ amount: Double, chroma: Double = 0.1) -> Double {
            var grade = EditorGrade()
            grade.variance = amount
            let h = degrees * .pi / 180
            let lab = grade.adjust(SIMD3(0.6, chroma * cos(h), chroma * sin(h)))
            XCTAssertEqual(lab.x, 0.6, accuracy: 1e-9)
            XCTAssertEqual(hypot(lab.y, lab.z), chroma, accuracy: 1e-9)
            return atan2(lab.z, lab.y) * 180 / .pi
        }
        XCTAssertLessThan(shifted(155, -1) - shifted(135, -1), 10)
        XCTAssertGreaterThan(shifted(155, 1) - shifted(135, 1), 30)
        XCTAssertLessThan(abs(shifted(40, -1) - 40), 1)
        XCTAssertEqual(shifted(155, 1, chroma: 0.001), 155, accuracy: 1e-8)
    }

    func testVarianceChangesEachVividColourAfterGamutMapping() {
        var low = EditorGrade()
        low.variance = -1
        var high = EditorGrade()
        high.variance = 1
        let patches: [SIMD3<Double>] = [
            SIMD3(1, 0, 0), SIMD3(1, 0.5, 0), SIMD3(1, 1, 0), SIMD3(0, 1, 0),
            SIMD3(0, 1, 1), SIMD3(0, 0, 1), SIMD3(0.6, 0, 1), SIMD3(1, 0, 1)
        ]
        for rgb in patches {
            let diff = high.apply(rgb) - low.apply(rgb)
            XCTAssertGreaterThan(max(abs(diff.x), abs(diff.y), abs(diff.z)), 5.0 / 255, String(describing: rgb))
        }
    }

    func testGamutAndMonochromeAfterLUT() throws {
        var look = LookAdjustments()
        look.editor.variance = -1
        look.editor.contrast = 1
        look.editor.saturation = 2
        look.editor.shadows = -1
        look.editor.highlights = 1
        for rgb in ColourChart.patches.joined() {
            let c = look.editor.apply(rgb)
            XCTAssertGreaterThanOrEqual(c.min(), 0)
            XCTAssertLessThanOrEqual(c.max(), 1)
        }
        let lut = try LUT3D(size: 2, rgba: Array(repeating: [Float(0.8), 0.3, 0.1, 1], count: 8).flatMap { $0 })
        look.editor.monochrome = true
        let grey = ColourChart.grade(SIMD3(repeating: 0.5), look: look, lut: lut)
        XCTAssertEqual(grey.x, grey.y, accuracy: 1e-6)
        XCTAssertEqual(grey.y, grey.z, accuracy: 1e-6)
    }

    func testCropKeepsEvenDimensionsAndClampsPan() {
        var c = PhotoCrop()
        c.aspect = .ratio1x1
        c.scale = 2
        c.x = 2
        c.y = -1
        XCTAssertEqual(c.rect(width: 4000, height: 3000), CropRect(x: 2500, y: 0, width: 1500, height: 1500))
        c.aspect = .ratio16x9
        let box = c.rect(width: 3000, height: 4000)
        XCTAssertEqual(box.height, 2000)
        XCTAssertEqual(box.width, 1124)
        XCTAssertEqual(box.x + box.width, 3000)
    }

    func testSavingAndReopeningRestoresAllEditsAndLeavesRAWMetadataAlone() throws {
        let preset = Preset(id: ArriLook.presetID, name: "ARRI", accentIndex: 10)
        var record = CaptureRecord(kind: .photo, presetID: preset.id, hasRAW: true, orientation: .landscapeLeft)
        record.importedRAWExtension = "dng"
        var edit = PhotoEdit(record: record, preset: preset)
        edit.exposure = -1.7
        edit.grade.contrast = 0.49
        edit.grade.pivot = 0.35
        edit.grade.variance = -0.6
        edit.grade.monochrome = true
        edit.crossover = 0.82
        edit.crop.aspect = .ratio3x2
        edit.crop.clockwise = 3
        edit.crop.y = -0.3
        edit.strength = 0.71
        edit.bloom = 0.14
        edit.texture.grainOverride = 0.63
        edit.texture.halationOverride = 0.31
        edit.write(to: &record, using: preset)
        let saved = try JSONDecoder().decode(CaptureRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(PhotoEdit(record: saved, preset: preset), edit)
        XCTAssertEqual(saved.importedRAWExtension, "dng")
        XCTAssertTrue(saved.hasRAW)
        XCTAssertEqual(saved.orientation, .landscapeLeft)
        XCTAssertNil(saved.photoEditingAspect)
        XCTAssertEqual(edit.applying(to: preset).grain, 0.63)
    }

    func testCustomPresetKeepsArriAndGradeWhenRelaunched() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = try PresetLibrary(storageDirectory: dir)
        let preset = try XCTUnwrap(library.preset(id: ArriLook.presetID))
        var edit = PhotoEdit()
        edit.crossover = -0.6
        edit.grade.variance = -0.25
        edit.grade.contrast = 0.5
        let saved = try library.addCustom(copying: edit.applying(to: preset), name: "Evening")
        let reopened = try PresetLibrary(storageDirectory: dir)
        let copy = try XCTUnwrap(reopened.preset(id: saved.id))
        XCTAssertTrue(copy.hasCrossover)
        XCTAssertEqual(copy.adjustments.crossover, -0.6)
        XCTAssertEqual(copy.adjustments.editor, edit.grade)
        XCTAssertEqual(reopened.preset(id: preset.id), preset)
    }

    func testUndoRedoAndNewEditsDiscardRedo() {
        var history = EditHistory<Int>()
        history.record(from: 0, to: 0)
        XCTAssertFalse(history.canUndo)
        history.record(from: 0, to: 5)
        history.record(from: 5, to: 8)
        XCTAssertEqual(history.undo(8), 5)
        XCTAssertEqual(history.redo(5), 8)
        XCTAssertEqual(history.undo(8), 5)
        history.record(from: 5, to: 6)
        XCTAssertFalse(history.canRedo)
        XCTAssertEqual(history.undo(6), 5)
        XCTAssertEqual(history.undo(5), 0)
    }
}
