@testable import CameraCore
import XCTest

final class VideoCollectionTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func testVideoLooksSitAfterTheClassics() {
        let ids = PresetCatalog.defaults().map(\.id)
        XCTAssertEqual(ids.count, PresetCatalog.defaultCount)
        XCTAssertEqual(Array(ids.dropFirst(PresetCatalog.classicCount).prefix(VideoCollection.ids.count)), VideoCollection.ids)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testEveryVideoEntryHasAtLeastOneLUT() {
        for entry in VideoCollection.entries {
            XCTAssertTrue(entry.hasVideo || entry.hasAppleLog, entry.id)
        }
        let pairs = Set(VideoCollection.entries.filter { $0.hasVideo && $0.hasAppleLog }.map(\.key))
        XCTAssertTrue(pairs.isSuperset(of: ["glost", "kodiac", "lectar", "sanda", "ivakin-cabinet", "ivakin-vision3"]))
        XCTAssertEqual(VideoCollection.entries.count, 26)
    }

    func testNewVideoLooksJoinAfterTheOnesAlreadyInstalled() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // An install from before the IvakinColor looks: classics, the first video looks.
        let older = PresetCatalog.defaults().filter { !$0.id.hasPrefix("video-ivakin-") }
        try JSONEncoder().encode(older).write(to: directory.appendingPathComponent("presets.json"))
        try "5".write(to: directory.appendingPathComponent("catalog-revision"), atomically: true, encoding: .utf8)
        let library = try PresetLibrary(storageDirectory: directory)
        XCTAssertEqual(library.presets.map(\.id), PresetCatalog.defaults().map(\.id))
    }

    func testBundledVideoLUTsArePresentAndParse() throws {
        // Tests run from the package root: App/Resources/LUTs holds the shipped files.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Resources/LUTs", isDirectory: true)
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try PresetLibrary(storageDirectory: directory, bundledLUTDirectory: root)
        for entry in VideoCollection.entries {
            if entry.hasVideo {
                let lut = try library.loadLUT(for: entry.id, slot: .video)
                XCTAssertNotNil(lut, entry.id)
            }
            if entry.hasAppleLog {
                // Log 2-only looks ship a .applelog2 file; Apple Log converts into it.
                let lut = entry.appleLog2
                    ? try library.loadAppleLog2LUT(for: entry.id)
                    : try library.loadLUT(for: entry.id, slot: .appleLog)
                XCTAssertNotNil(lut, entry.id)
            }
        }
    }

    func testColourVarianceChangesEveryBundledColourLookIncludingNeutral() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Resources/LUTs", isDirectory: true)
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try PresetLibrary(storageDirectory: directory, bundledLUTDirectory: root)
        let mono = ["preset-2", "video-chromadark", "video-monobw"]
        let colors = ColourChart.patches.dropFirst().flatMap { $0 }
        for preset in library.presets {
            var lut = try library.loadLUT(for: preset.id, slot: .photo)
                ?? library.loadLUT(for: preset.id, slot: .video)
            if preset.hasCrossover {
                func table(_ name: String) throws -> LUT3D {
                    try LUT3D.parse(data: Data(contentsOf: root.appendingPathComponent(name)), fileExtension: "lut")
                }
                lut = try ArriLook.Pair(a: table("arri-a.lut"), b: table("arri-b.lut"), slot: .photo, size: 17)
                    .mixed(crossover: 0)
            }
            XCTAssertEqual(lut == nil, preset.id == PresetCatalog.neutralID, preset.name)
            var low = preset.adjustments
            var high = low
            low.editor.variance = -1
            high.editor.variance = 1
            let changed = colors.filter { rgb in
                let delta = ColourChart.grade(rgb, look: high, lut: lut) - ColourChart.grade(rgb, look: low, lut: lut)
                return max(abs(delta.x), abs(delta.y), abs(delta.z)) > 3.0 / 255
            }
            if mono.contains(preset.id) {
                XCTAssertTrue(changed.isEmpty, preset.name)
            } else {
                XCTAssertGreaterThan(changed.count, colors.count / 3, preset.name)
            }
        }
    }

    func testAppleLogOnlyLooksHaveNoRec709LUT() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try PresetLibrary(storageDirectory: directory, bundledLUTDirectory: nil)
        XCTAssertEqual(VideoCollection.entry(id: "video-anji")?.subtitle, "Log • SDR adapt")
        XCTAssertEqual(VideoCollection.entry(id: "video-glost")?.subtitle, "Video • Apple Log")
        XCTAssertEqual(VideoCollection.entry(id: "video-alpina")?.subtitle, "Video • LUT")
        XCTAssertNil(library.lutURL(for: "video-anji", slot: .video))
    }
}
