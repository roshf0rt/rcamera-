import AVFoundation
import CameraCore
import Foundation
import Observation
import SwiftUI
import UIKit

/// App-wide state: settings, presets, captures, and the plumbing that turns camera output into saved files.
@MainActor
@Observable
final class AppModel {
    let engine: CameraEngine
    @ObservationIgnored let volumeShutter = VolumeShutter()
    let location = LocationProvider()
    let level = LevelMonitor()
    let orientation = OrientationMonitor()

    private(set) var settings: AppSettings
    private(set) var presets: [Preset]
    private(set) var captures: [CaptureRecord]
    private(set) var processingCount = 0
    /// Log videos being graded, 0 to 1, by record id.
    var videoProgress: [UUID: Double] = [:]
    var alert: String?

    @ObservationIgnored private let presetLibrary: PresetLibrary
    @ObservationIgnored private let captureStore: CaptureStore
    @ObservationIgnored private let settingsStore: SettingsStore
    @ObservationIgnored private var lookTask: Task<Void, Never>?
    @ObservationIgnored private var cacheOrder: [String] = []
    @ObservationIgnored private var lookCache: [String: FilmLook] = [:]
    @ObservationIgnored private var arriPairTasks: [LUTSlot: Task<ArriLook.Pair?, Never>] = [:]

    init() {
        Diagnostics.log("launch version=\(SettingsView.version) iOS=\(UIDevice.current.systemVersion)")
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RCamera", isDirectory: true)
        do {
            presetLibrary = try PresetLibrary(
                storageDirectory: base.appendingPathComponent("Presets", isDirectory: true),
                bundledLUTDirectory: Bundle.main.url(forResource: "LUTs", withExtension: nil)
            )
            captureStore = try CaptureStore(directory: base.appendingPathComponent("Captures", isDirectory: true))
        } catch {
            fatalError("Could not create app storage: \(error)")
        }
        settingsStore = SettingsStore(url: base.appendingPathComponent("settings.json"))

        var loaded = settingsStore.load()
        if !presetLibrary.presets.contains(where: { $0.id == loaded.selectedPresetID && !$0.isHidden }) {
            loaded.selectedPresetID = presetLibrary.presets.first(where: { !$0.isHidden })?.id ?? "preset-1"
        }
        settings = loaded
        presets = presetLibrary.presets
        captures = captureStore.records
        engine = CameraEngine(settings: loaded)

        _ = try? captureStore.purgeExpiredRAW()
        captures = captureStore.records

        engine.onSourceChanged = { [weak self] in self?.pushLooks() }
        engine.onPhoto = { [weak self] result in self?.ingest(photo: result) }
        engine.onVideo = { [weak self] url, keepsLog, log2 in self?.ingest(videoAt: url, keepsLog: keepsLog, log2: log2) }
        engine.onModeChanged = { [weak self] mode in self?.updateSettings { $0.lastCaptureMode = mode } }
        engine.onFormatFallback = { [weak self] format in
            self?.updateSettings {
                $0.videoFPS = format.fps
                $0.videoResolution = format.width >= 3840 ? .uhd4K : .hd1080
            }
        }
        volumeShutter.onPress = { [weak self] in self?.engine.shutterTapped() }
        NotificationCenter.default.addObserver(forName: .takePhotoRequested, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.engine.shutterTapped() }
        }
        pushLooks()
        syncCameraControls()
    }

    /// The Camera Control button's lists: presets, grain and halation.
    func syncCameraControls() {
        let presets = visiblePresets
        let selected = presets.firstIndex { $0.id == settings.selectedPresetID } ?? 0
        let levels = GrainLevel.allCases
        let pickers: [CaptureSessionController.ControlPicker] = [
            .init(title: "Preset", symbol: "camera.filters", titles: presets.map(\.name), selected: selected) { [weak self] index in
                Task { @MainActor in
                    guard let self, self.visiblePresets.indices.contains(index) else { return }
                    self.selectPreset(self.visiblePresets[index].id)
                }
            },
            .init(title: "Grain", symbol: "circle.grid.3x3", titles: levels.map(\.label), selected: levels.firstIndex(of: settings.grainLevel) ?? 0) { [weak self] index in
                Task { @MainActor in self?.updateSettings { $0.grainLevel = levels[index] } }
            },
            .init(title: "Halation", symbol: "sun.max", titles: levels.map(\.label), selected: levels.firstIndex(of: settings.halationLevel) ?? 0) { [weak self] index in
                Task { @MainActor in self?.updateSettings { $0.halationLevel = levels[index] } }
            },
        ]
        engine.controller.setControlPickers(pickers)
    }

    /// Creates a custom preset, from scratch (`base` nil) or from another preset's look and LUTs, with
    /// its own card colours and optional cover photo. Selects it and returns its id.
    @discardableResult
    func createPreset(name: String, base: Preset?, accentIndex: Int, cover: Data?, select: Bool = true) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let added = try presetLibrary.addCustom(copying: base, name: trimmed.isEmpty ? "New Preset" : trimmed, accentIndex: accentIndex)
            if let cover { setCover(cover, for: added.id) }
            presets = presetLibrary.presets
            syncCameraControls()
            if select { selectPreset(added.id) }
            return added.id
        } catch {
            alert = error.localizedDescription
            return nil
        }
    }

    /// Puts a built-in preset back to how it ships.
    func resetPreset(id: String) {
        do {
            try presetLibrary.resetBuiltIn(id: id)
            presets = presetLibrary.presets
            syncCameraControls()
            invalidateLooks(for: id)
        } catch {
            alert = error.localizedDescription
        }
    }

    /// Card pictures of custom presets, loaded on demand.
    private(set) var covers: [String: UIImage] = [:]
    @ObservationIgnored private var missingCovers: Set<String> = []

    func cover(for presetID: String) -> UIImage? {
        if let cached = covers[presetID] { return cached }
        guard !missingCovers.contains(presetID) else { return nil }
        guard let url = presetLibrary.coverURL(for: presetID), let image = UIImage(contentsOfFile: url.path) else {
            missingCovers.insert(presetID)
            return nil
        }
        // Loaded lazily from a view's body, so the cache is filled outside the update.
        Task { @MainActor in self.covers[presetID] = image }
        return image
    }

    /// Stores a photo (or with nil removes it) as a preset's card picture, downsized to 600 px.
    func setCover(_ data: Data?, for presetID: String) {
        let jpeg = data.flatMap { UIImage(data: $0) }.flatMap { Self.coverJPEG($0) }
        do {
            try presetLibrary.setCover(jpeg, for: presetID)
            missingCovers.remove(presetID)
            covers[presetID] = jpeg.flatMap { UIImage(data: $0) }
        } catch {
            alert = error.localizedDescription
        }
    }

    private static func coverJPEG(_ image: UIImage) -> Data? {
        let longSide = max(image.size.width, image.size.height)
        let factor = min(1, 600 / max(longSide, 1))
        let size = CGSize(width: image.size.width * factor, height: image.size.height * factor)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return small.jpegData(compressionQuality: 0.85)
    }

    /// Deletes a custom preset. Built-in presets are never removed.
    /// Reorders the presets, as the camera's picker and Camera Control list them.
    func movePresets(from source: IndexSet, to destination: Int) {
        var ids = presets.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        do {
            try presetLibrary.reorder(ids)
            presets = presetLibrary.presets
            syncCameraControls()
        } catch {
            alert = error.localizedDescription
        }
    }

    func deletePreset(id: String) {
        do {
            try presetLibrary.removeCustom(id: id)
            presets = presetLibrary.presets
            syncCameraControls()
            lookCache = lookCache.filter { !$0.key.hasPrefix("\(id)|") }
            covers[id] = nil
            if settings.selectedPresetID == id, let first = visiblePresets.first { selectPreset(first.id) }
        } catch {
            alert = error.localizedDescription
        }
    }

    /// Writes a preset's JSON to a file the share sheet can send. Nil when it cannot be written.
    func exportPreset(id: String) -> URL? {
        guard let preset = preset(id: id), let data = try? presetLibrary.exportData(for: id) else { return nil }
        let safeName = preset.name.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safeName).rcpreset.json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Starts or stops the volume-button shutter. Called when the setting changes and when the camera
    /// comes to the foreground or goes to the background.
    func syncVolumeShutter(active: Bool) {
        if active && settings.volumeShutter {
            volumeShutter.start()
        } else {
            volumeShutter.stop()
        }
    }

    // MARK: Settings

    func updateSettings(_ change: (inout AppSettings) -> Void) {
        var updated = settings
        change(&updated)
        if engine.isRecording {
            updated.videoFPS = settings.videoFPS
            updated.videoResolution = settings.videoResolution
            updated.videoProfile = settings.videoProfile
            updated.autoMotion = settings.autoMotion
            updated.separateCameras = settings.separateCameras
        } else if updated.videoResolution != settings.videoResolution,
                  let rates = engine.frameRates[updated.videoResolution.size.width], !rates.isEmpty,
                  !rates.contains(updated.videoFPS) {
            updated.videoFPS = FormatChooser.supportedFPS(updated.videoFPS, available: rates)
        }
        guard updated != settings else { return }
        let togglesChanged = updated.grainLevel != settings.grainLevel
            || updated.halationLevel != settings.halationLevel

        settings = updated
        try? settingsStore.save(updated)
        engine.update(settings: updated)
        syncCameraControls()
        if togglesChanged { pushLooks() }
    }

    func binding<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { self.settings[keyPath: keyPath] },
            set: { newValue in self.updateSettings { $0[keyPath: keyPath] = newValue } }
        )
    }

    // MARK: Presets

    var selectedPreset: Preset {
        presets.first { $0.id == settings.selectedPresetID && !$0.isHidden } ?? visiblePresets.first ?? presets[0]
    }

    /// The presets the camera offers, in order; hidden ones are only listed in Settings.
    var visiblePresets: [Preset] {
        presets.filter { !$0.isHidden }
    }

    /// Shows or hides a preset on the camera. Hiding the selected one moves the camera to the first visible one.
    func setPresetHidden(_ hidden: Bool, id: String) {
        do {
            try presetLibrary.setHidden(hidden, id: id)
            presets = presetLibrary.presets
            syncCameraControls()
            if hidden, settings.selectedPresetID == id, let first = visiblePresets.first { selectPreset(first.id) }
        } catch {
            alert = error.localizedDescription
        }
    }

    func selectPreset(_ id: String) {
        guard id != settings.selectedPresetID else { return }
        updateSettings { $0.selectedPresetID = id }
        pushLooks()
    }

    static let importedOriginalPreset = Preset(id: "rcamera-import-original", name: "Original", accentIndex: 0)

    func preset(id: String) -> Preset? {
        id == Self.importedOriginalPreset.id ? Self.importedOriginalPreset : presets.first { $0.id == id }
    }

    func hasLUT(_ presetID: String, slot: LUTSlot) -> Bool {
        presetLibrary.hasLUT(for: presetID, slot: slot)
    }

    func hasAnyLUT(_ presetID: String) -> Bool {
        presetLibrary.hasAnyLUT(for: presetID)
    }

    func updatePreset(_ preset: Preset) {
        do {
            try presetLibrary.update(preset)
            presets = presetLibrary.presets
            syncCameraControls()
            lookCache = lookCache.filter { !$0.key.hasPrefix("\(preset.id)|") }
            if preset.id == settings.selectedPresetID { pushLooks() }
        } catch {
            alert = error.localizedDescription
        }
    }

    /// Reads and validates the file off the main thread, then stores it. Returns an error message, or nil on success.
    func importLUT(from url: URL, presetID: String, slot: LUTSlot) async -> String? {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            let prepared = try await Task.detached(priority: .userInitiated) { try LUTImport.prepare(url: url) }.value
            try presetLibrary.commit(prepared, for: presetID, slot: slot)
            invalidateLooks(for: presetID)
            return nil
        } catch let error as LUTError {
            return Self.describe(error)
        } catch {
            return error.localizedDescription
        }
    }

    func removeLUT(presetID: String, slot: LUTSlot) {
        try? presetLibrary.removeLUT(for: presetID, slot: slot)
        invalidateLooks(for: presetID)
    }

    private func invalidateLooks(for presetID: String) {
        lookCache = lookCache.filter { !$0.key.hasPrefix("\(presetID)|") }
        if presetID == settings.selectedPresetID { pushLooks() }
    }

    nonisolated static func parseLUT(_ url: URL?) -> LUT3D? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? LUT3D.parse(data: data, fileExtension: url.pathExtension.lowercased())
    }

    /// The preset's look for one kind of input, without the camera-screen toggles. LUTs are parsed off the
    /// main thread, so neither the camera nor Redevelop stutters when switching presets.
    ///
    /// A missing photo LUT falls back to the video one and back. A missing Apple Log LUT becomes the neutral
    /// Apple Log → Rec.709 conversion followed by the video LUT, so the camera can stay in Apple Log for
    /// every preset (as Lampa does with its `neutral_appleLog`).
    func baseLook(for preset: Preset, slot: LUTSlot = .photo) async -> FilmLook {
        if preset.id == Self.importedOriginalPreset.id { return .identity }
        // ARRI mixes two bundled LUTs, so its look depends on the Crossover slider as well.
        let usesArriPair = preset.hasCrossover && !presetLibrary.hasAnyLUT(for: preset.id)
        let crossover = preset.adjustments.crossover
        let key = usesArriPair ? "\(preset.id)|\(slot.rawValue)|\(crossover)" : "\(preset.id)|\(slot.rawValue)"
        if let cached = lookCache[key] { return cached }
        let photoURL = presetLibrary.lutURL(for: preset.id, slot: .photo)
        let videoURL = presetLibrary.lutURL(for: preset.id, slot: .video)
        let logURL = presetLibrary.lutURL(for: preset.id, slot: .appleLog)
        let log2URL = presetLibrary.appleLog2URL(for: preset.id)
        let pair = usesArriPair ? await arriPair(for: slot) : nil
        let lut: LUT3D? = await Task.detached(priority: .userInitiated) {
            if let pair { return pair.mixed(crossover: crossover) }
            switch slot {
            case .photo:
                return Self.parseLUT(photoURL ?? videoURL)
            case .video:
                return Self.parseLUT(videoURL ?? photoURL)
            case .appleLog:
                if let log = Self.parseLUT(logURL) { return log }
                // A look made for Apple Log 2 only: Apple Log frames are turned into Apple Log 2 first.
                if let log2 = Self.parseLUT(log2URL) { return AppleLog.forLog1(log2) }
                let neutral = Self.neutralAppleLog
                return Self.parseLUT(videoURL ?? photoURL).map { neutral.followed(by: $0) } ?? neutral
            }
        }.value
        if let cached = lookCache[key] { return cached }
        var adjustments = preset.adjustments
        // The camera has no dynamic-range control: shadows are lifted afterwards, in Redevelop.
        adjustments.dynamicRange = 1
        // LUT strength is a photo setting; video and Apple Log always take the whole LUT.
        if slot != .photo { adjustments.filmStrength = 1 }
        let look = FilmLook(lut: lut, grain: preset.grain, halation: preset.halation, adjustments: adjustments)
        // Every slider step makes a new 65^3 LUT (4 MB), so only the newest ARRI mix of each kind is kept.
        if usesArriPair { lookCache = lookCache.filter { !$0.key.hasPrefix("\(preset.id)|\(slot.rawValue)|") } }
        if !Task.isCancelled { cache(look, key: key) }
        return look
    }

    /// The two ARRI LUTs baked for one kind of input. The first request for a kind does the work (a fraction
    /// of a second); everything after, including requests made while it runs, shares the result.
    private func arriPair(for slot: LUTSlot) async -> ArriLook.Pair? {
        if let task = arriPairTasks[slot] { return await task.value }
        let directory = Bundle.main.url(forResource: "LUTs", withExtension: nil)
        let task = Task.detached(priority: .userInitiated) { () -> ArriLook.Pair? in
            guard let directory,
                  let a = Self.parseLUT(directory.appendingPathComponent("arri-a.lut")),
                  let b = Self.parseLUT(directory.appendingPathComponent("arri-b.lut"))
            else { return nil }
            return ArriLook.Pair(a: a, b: b, slot: slot)
        }
        arriPairTasks[slot] = task
        return await task.value
    }

    nonisolated static let neutralAppleLog = AppleLog.neutralRec709LUT()

    /// The preset's Apple Log look for Apple Log 2 frames: the exact Log 2 → Log conversion baked in front of its
    /// Apple Log LUT (or the neutral chain), so Log LUTs work unchanged.
    func appleLog2Look(for preset: Preset) async -> FilmLook {
        let key = "\(preset.id)|appleLog2|\(preset.adjustments.crossover)"
        if let cached = lookCache[key] { return cached }
        let base = await baseLook(for: preset, slot: .appleLog)
        let log2URL = presetLibrary.appleLog2URL(for: preset.id)
        let lut = base.lut
        // The preset's own Apple Log 2 LUT when it has one, otherwise its Apple Log chain behind the conversion.
        let converted = await Task.detached(priority: .userInitiated) {
            Self.parseLUT(log2URL) ?? AppleLog.forLog2(lut ?? Self.neutralAppleLog)
        }.value
        if let cached = lookCache[key] { return cached }
        let look = FilmLook(lut: converted, grain: base.grain, halation: base.halation, adjustments: base.adjustments)
        // ARRI makes a new mix on every Crossover step; keep only the newest.
        if preset.hasCrossover { lookCache = lookCache.filter { !$0.key.hasPrefix("\(preset.id)|appleLog2|") } }
        if !Task.isCancelled { cache(look, key: key) }
        return look
    }

    /// The preset's look with grain and halation at the given levels, as on the camera screen.
    func leveledLook(for preset: Preset, grain: GrainLevel, halation: EffectLevel, shadowLift: Double = 0) async -> FilmLook {
        let base = await baseLook(for: preset)
        let look = base.with(
            grain: min(1, base.grain * grain.multiplier),
            halation: base.halation * halation.multiplier,
            adjustments: base.adjustments
        )
        guard shadowLift != 0 else { return look }
        return look.with { $0.dynamicRange = ShadowLift.dynamicRange(for: shadowLift) }
    }

    /// Reuse the preset's uploaded LUT for colour, intensity and texture adjustments.
    func photoLook(for preset: Preset, edit: PhotoEdit) async -> FilmLook {
        var source = preset
        if source.hasCrossover { source.adjustments.crossover = edit.crossover }
        let base = await baseLook(for: source)
        let edited = edit.applying(to: source)
        var a = edited.adjustments
        a.dynamicRange = ShadowLift.dynamicRange(for: edit.legacyShadows)
        return base.with(grain: edited.grain, halation: edited.halation, adjustments: a, flashFillEV: edit.flashFillEV)
    }

    /// The preset's look with the camera-screen grain and halation toggles applied.
    func cameraLook(for preset: Preset, slot: LUTSlot = .photo) async -> FilmLook {
        let base = await baseLook(for: preset, slot: slot)
        return atCameraLevels(base)
    }

    /// The camera-screen grain and halation levels on a look.
    private func atCameraLevels(_ base: FilmLook) -> FilmLook {
        base.with(
            grain: min(1, base.grain * settings.grainLevel.multiplier),
            halation: base.halation * settings.halationLevel.multiplier,
            adjustments: base.adjustments
        )
    }

    /// Resolves the selected preset in the background, then hands it to the camera. The old look stays on
    /// screen until then, and the camera crossfades to the new one.
    private func pushLooks() {
        lookTask?.cancel()
        let preset = selectedPreset
        let source = engine.source
        lookTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let base: FilmLook
            switch source {
            case .photo: base = await baseLook(for: preset)
            case .sdr: base = await baseLook(for: preset, slot: .video)
            case .log: base = await baseLook(for: preset, slot: .appleLog)
            case .log2: base = await appleLog2Look(for: preset)
            }
            guard !Task.isCancelled else { return }
            // Upload on a worker, before the capture queue sees the new look.
            await Task.detached(priority: .userInitiated) {
                if let device = MetalGrader.shared?.device { _ = base.texture(on: device) }
            }.value
            guard !Task.isCancelled, preset.id == selectedPreset.id else { return }
            engine.setLook(atCameraLevels(base), for: source)
        }
    }

    private func cache(_ look: FilmLook, key: String) {
        // A 65³ LUT plus its GPU copy takes over 6 MiB. Keep a bounded working set.
        cacheOrder.removeAll { $0 == key || lookCache[$0] == nil }
        cacheOrder.append(key)
        lookCache[key] = look
        while cacheOrder.count > 10 { lookCache.removeValue(forKey: cacheOrder.removeFirst()) }
    }

    private static func describe(_ error: LUTError) -> String {
        switch error {
        case .unsupportedFormat(let ext): "Unsupported file type “\(ext)”. Use .cube or .lut."
        case .unsupported1DLUT: "1D LUTs are not supported. Use a 3D LUT."
        case .unsupportedDomain: "LUTs with a custom input domain are not supported."
        case .invalidSize(let size): "Unsupported LUT size \(size). Use a size between 2 and 128."
        case .invalidData(let detail): "The LUT file is damaged: \(detail)."
        }
    }

    // MARK: Captures

    func url(_ file: CaptureFile, for record: CaptureRecord) -> URL {
        captureStore.url(file, for: record.id)
    }

    /// What Share sends: the photo, or the video as it is shown.
    func shareURL(for record: CaptureRecord) -> URL {
        record.kind == .video ? videoURL(for: record) : url(.processed, for: record)
    }

    func fileExists(_ file: CaptureFile, for record: CaptureRecord) -> Bool {
        captureStore.fileExists(file, for: record.id)
    }

    func rawFiles() -> [CaptureStore.RAWFile] { captureStore.rawFiles() }

    /// Deletes RAW files (all when `ids` is nil); photos stay and redevelop from the camera image.
    @discardableResult
    func removeRAW(ids: Set<UUID>? = nil) -> Int64 {
        let freed = (try? captureStore.removeRAW(ids: ids)) ?? 0
        captures = captureStore.records
        return freed
    }

    func daysUntilRAWExpires(_ record: CaptureRecord) -> Int {
        captureStore.daysUntilRAWExpires(record)
    }

    func toggleFavorite(_ record: CaptureRecord) {
        var updated = record
        updated.isFavorite.toggle()
        try? captureStore.update(updated)
        captures = captureStore.records
    }

    func delete(_ record: CaptureRecord) {
        try? captureStore.remove(id: record.id)
        captures = captureStore.records
    }

    func importRAWPhoto(_ data: Data) async throws -> UUID {
        let result = await Task.detached(priority: .userInitiated) { PhotoPipeline.importRAW(data) }.value
        guard let result else {
            throw RAWPhotoImportError.unsupported
        }
        var record = CaptureRecord(kind: .photo, presetID: Self.importedOriginalPreset.id, hasRAW: true,
                                   grainLevel: .off, halationLevel: .off)
        record.importedRAWExtension = result.fileExtension
        let folder = captureStore.folder(for: record.id)
        let rawURL = captureStore.url(.rawDNG, for: record)
        let originalURL = captureStore.url(.original, for: record)
        let processedURL = captureStore.url(.processed, for: record)
        let thumbnailURL = captureStore.url(.thumbnail, for: record)
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: rawURL, options: .atomic)
                try result.preview.heic.write(to: originalURL, options: .atomic)
                do { try FileManager.default.linkItem(at: originalURL, to: processedURL) }
                catch { try result.preview.heic.write(to: processedURL, options: .atomic) }
                try result.preview.thumbnail.write(to: thumbnailURL, options: .atomic)
            }.value
            try captureStore.add(record)
            captures = captureStore.records
            return record.id
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private actor PhotoWorker {
        func develop(_ photo: CameraEngine.PhotoResult, look: FilmLook, frame: FrameStyle, preset: Preset) -> PhotoPipeline.Developed? {
            autoreleasepool {
                var grade = look
                if let meter = photo.flashMeter, meter.ev100 > 7, let data = photo.processed,
                   let luma = PhotoPipeline.flashLuma(data) {
                    let fill = meter.fillEV(fired: true, captured: luma)
                    Diagnostics.log("\(photo.trace) flash ambient_ev=\(meter.ev100) preview=\(meter.preview ?? -1) captured=\(luma) fill_ev=\(fill)")
                    if fill > 0 {
                        grade = look.with(grain: look.grain, halation: look.halation,
                                          adjustments: look.adjustments, flashFillEV: fill)
                    }
                }
                var result = PhotoPipeline.develop(raw: photo.raw, processed: photo.processed, look: grade,
                                      aspect: photo.aspect, mirror: photo.mirror, frame: frame,
                                      label: preset.name, accentIndex: preset.accentIndex,
                                      orientation: photo.orientation, crop: photo.crop, useCompanion: photo.proRAW)
                if grade.flashFillEV > 0 { result?.flashFillEV = grade.flashFillEV }
                return result
            }
        }
    }

    private let photoWorker = PhotoWorker()

    private func ingest(photo: CameraEngine.PhotoResult) {
        processingCount += 1
        let preset = selectedPreset
        let saveLocation = settings.savesLocation
        let grainLevel = settings.grainLevel
        let halationLevel = settings.halationLevel
        let frame = settings.frame

        Task {
            let id = UUID()
            let folder = captureStore.folder(for: id)
            // Persist originals while the GPU develops the companion image.
            let start = Diagnostics.now
            let originals = Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let pending = await photo.pendingDNG?.value
                let raw = photo.raw ?? pending
                if photo.pendingDNG != nil {
                    Diagnostics.log("\(photo.trace) dng.ready bytes=\(raw?.count ?? 0)", since: photo.shutterTime)
                }
                try raw?.write(to: folder.appendingPathComponent(CaptureFile.rawDNG.rawValue), options: .atomic)
                try photo.processed?.write(to: folder.appendingPathComponent(CaptureFile.original.rawValue), options: .atomic)
                Diagnostics.log("\(photo.trace) originals.written", since: start)
            }
            let placeTask = Task { saveLocation ? await location.currentPlaceName() : nil }
            let look = await cameraLook(for: preset, slot: .photo)
            defer { processingCount -= 1 }
            Diagnostics.log("\(photo.trace) look.ready", since: start)
            let developStart = Diagnostics.now
            var developed = await photoWorker.develop(photo, look: look, frame: frame, preset: preset)
            Diagnostics.log("\(photo.trace) render.finished", since: developStart)
            let pending = await photo.pendingDNG?.value
            if photo.pendingDNG != nil && pending == nil {
                alert = "RAW not saved: the camera returned no RAW file."
            }
            if developed == nil, photo.pendingDNG != nil {
                var fallback = photo
                fallback.raw = pending
                fallback.pendingDNG = nil
                fallback.proRAW = false
                developed = await photoWorker.develop(fallback, look: look, frame: frame, preset: preset)
            }
            Diagnostics.log("\(photo.trace) develop success=\(developed != nil)", since: developStart)
            guard let developed else {
                _ = await originals.result
                try? FileManager.default.removeItem(at: folder)
                alert = "The photo could not be processed."
                return
            }

            let hasRAW = photo.raw != nil || pending != nil
            var record = CaptureRecord(
                id: id, date: photo.date,
                kind: .photo,
                presetID: preset.id,
                aspect: photo.aspect,
                hasRAW: hasRAW,
                placeName: await placeTask.value,
                rawExposureOffset: developed.rawExposureOffset,
                mirrored: photo.mirror,
                frame: frame,
                grainLevel: grainLevel,
                halationLevel: halationLevel,
                orientation: photo.orientation,
                crossover: preset.id == ArriLook.presetID ? preset.adjustments.crossover : nil
            )
            record.flashFillEV = developed.flashFillEV
            record.crop = photo.crop
            record.pendingRAWCalibration = hasRAW && photo.proRAW && photo.processed != nil
            do {
                try await originals.value
                let files: [(CaptureFile, Data?)] = [(.processed, developed.heic), (.thumbnail, developed.thumbnail)]
                try await Task.detached(priority: .userInitiated) {
                    for (file, data) in files {
                        try data?.write(to: folder.appendingPathComponent(file.rawValue), options: .atomic)
                    }
                }.value
                try captureStore.add(record)
                captures = captureStore.records
                Diagnostics.log("\(photo.trace) gallery.ready", since: photo.shutterTime)
                Haptics.notify(.success)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                Diagnostics.log("\(photo.trace) save.error code=\((error as NSError).code)", since: photo.shutterTime)
                alert = error.localizedDescription
                return
            }

            do {
                let saveStart = Diagnostics.now
                try await PhotoLibrarySaver.savePhoto(
                    heicURL: captureStore.url(.processed, for: record.id),
                    rawURL: hasRAW ? captureStore.url(.rawDNG, for: record.id) : nil
                )
                Diagnostics.log("\(photo.trace) library.saved", since: saveStart)
            } catch {
                Diagnostics.log("\(photo.trace) save.error code=\((error as NSError).code)", since: photo.shutterTime)
                alert = error.localizedDescription
            }
        }
    }

    private func inputProfile(for track: AVAssetTrack) async -> AppSettings.VideoProfile {
        let formats = (try? await track.load(.formatDescriptions)) ?? []
        var transfers: [String] = []
        var primaries: [String] = []
        for format in formats {
            guard let extensions = CMFormatDescriptionGetExtensions(format) else { continue }
            let tags = extensions as NSDictionary
            if #available(iOS 17.2, *),
               let log = tags[kCMFormatDescriptionExtension_LogTransferFunction] as? String {
                transfers.append(log == (kCMFormatDescriptionLogTransferFunction_AppleLog as String) ? "Apple Log" : log)
            }
            // Also support literal values written by third-party cameras and
            // newer identifiers on systems predating their SDK constants.
            for key in ["LogTransferFunction", "TransferFunction"] {
                if let value = tags[key] as? String { transfers.append(value) }
            }
            if let value = tags[kCMFormatDescriptionExtension_ColorPrimaries] as? String { primaries.append(value) }
        }
        return .imported(transfers: transfers, primaries: primaries)
    }

    /// Takes ownership of a temporary copy only. Never move or delete a Files URL.
    func importVideo(_ input: URL) async throws -> CaptureRecord {
        defer { try? FileManager.default.removeItem(at: input) }
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoRedeveloper.Failure.noVideo
        }
        let size = try await track.load(.naturalSize)
        guard size.width > 0, size.height > 0, let thumb = await Self.videoThumbnail(url: input) else {
            throw VideoRedeveloper.Failure.cannotRead
        }
        var record = CaptureRecord(kind: .video, presetID: PresetCatalog.neutralID, aspect: .ratio16x9)
        record.videoInput = await inputProfile(for: track)
        Diagnostics.log("video.import input=\(record.videoInput.rawValue)")
        let folder = captureStore.folder(for: record.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try FileManager.default.moveItem(at: input, to: captureStore.url(.video, for: record.id))
            try captureStore.write(thumb, as: .thumbnail, for: record.id)
            try captureStore.add(record)
            captures = captureStore.records
            return record
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func ingest(videoAt tempURL: URL, keepsLog: Bool, log2: Bool = false) {
        let preset = selectedPreset
        let saveLocation = settings.savesLocation
        let grain = settings.grainLevel
        let halation = settings.halationLevel

        Task {
            let place = saveLocation ? await location.currentPlaceName() : nil
            let record = CaptureRecord(
                kind: .video,
                presetID: preset.id,
                aspect: .ratio16x9,
                placeName: place,
                grainLevel: grain,
                halationLevel: halation,
                logVideo: keepsLog,
                logVersion2: keepsLog && log2,
                crossover: preset.id == ArriLook.presetID ? preset.adjustments.crossover : nil
            )
            do {
                let destination = captureStore.url(.video, for: record.id)
                try FileManager.default.createDirectory(at: captureStore.folder(for: record.id), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: tempURL, to: destination)
                if let thumbnail = await Self.videoThumbnail(url: destination) {
                    try captureStore.write(thumbnail, as: .thumbnail, for: record.id)
                }
                try captureStore.add(record)
                captures = captureStore.records
                // Flat Log is saved as it is, so it can be downloaded and graded elsewhere; the preset is applied
                // later, from the gallery's Redevelop.
                try await PhotoLibrarySaver.saveVideo(url: destination)
            } catch {
                alert = error.localizedDescription
            }
        }
    }

    /// The video to play and share: the graded one once it is developed, otherwise the file as recorded.
    func videoURL(for record: CaptureRecord) -> URL {
        fileExistsForVideo(record) ? url(.processedVideo, for: record) : url(.video, for: record)
    }

    private func fileExistsForVideo(_ record: CaptureRecord) -> Bool {
        captureStore.fileExists(.processedVideo, for: record.id)
    }

    /// SDR recordings already include the camera look. Start without a second
    /// creative LUT. Flat Log recordings start with their capture look.
    func videoEdit(for record: CaptureRecord) -> PhotoEdit {
        let freshSDR = !record.logVideo && record.editorGrade == nil
        let fallback = Preset(id: PresetCatalog.neutralID, name: "Neutral", accentIndex: 11)
        let chosen = freshSDR ? fallback : preset(id: record.presetID) ?? fallback
        var edit = PhotoEdit(record: record, preset: chosen)
        edit.presetID = chosen.id
        if freshSDR {
            edit.texture = PhotoTexture(grain: .medium, halation: .medium)
            edit.crossover = 0
        }
        return edit
    }

    private static let cleanLog = FilmLook(lut: neutralAppleLog, grain: 0)
    private static let cleanLog2 = FilmLook(lut: AppleLog.forLog2(neutralAppleLog), grain: 0)

    func videoDevelopLook(edit: PhotoEdit) async -> FilmLook? {
        guard var preset = preset(id: edit.presetID) else { return nil }
        if preset.hasCrossover { preset.adjustments.crossover = edit.crossover }
        let base: FilmLook
        if edit.videoInput == .log2 { base = await appleLog2Look(for: preset) }
        else { base = await baseLook(for: preset, slot: edit.videoInput.isLog ? .appleLog : .video) }
        let resolved = edit.applying(to: preset)
        var a = resolved.adjustments
        let light = LogLight.split(edit: edit, log: edit.videoInput.isLog, adjustments: &a)
        let neutral: FilmLook? = edit.videoInput.isLog && a.filmStrength < 1
            ? (edit.videoInput == .log2 ? Self.cleanLog2 : Self.cleanLog) : nil
        return base.with(grain: resolved.grain, halation: resolved.halation, adjustments: a, logBase: neutral, logLight: light)
    }

    /// Export from the immutable capture, never from a previous render.
    func redevelopVideo(_ record: CaptureRecord, edit stored: PhotoEdit) async -> Bool {
        let edit = stored.effective()
        guard videoProgress[record.id] == nil, let preset = preset(id: edit.presetID),
              let look = await videoDevelopLook(edit: edit) else { return false }
        let id = record.id
        let source = captureStore.url(.video, for: id)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("redevelop-\(UUID().uuidString).mov")
        videoProgress[id] = 0
        defer { videoProgress[id] = nil }
        do {
            try await VideoRedeveloper.develop(source: source, output: temporary, look: look, log: edit.videoInput.isLog, crop: edit.crop, trim: edit.trim, muted: edit.disabled.contains(.audio), bitrate: settings.videoBitrate) { [weak self] value in
                Task { @MainActor in
                    if self?.videoProgress[id] != nil { self?.videoProgress[id] = value }
                }
            }
            let output = captureStore.url(.processedVideo, for: id)
            if FileManager.default.fileExists(atPath: output.path) {
                _ = try FileManager.default.replaceItemAt(output, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: output)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            alert = error.localizedDescription
            return false
        }
        var updated = captureStore.record(id: id) ?? record
        stored.write(to: &updated, using: preset)
        let output = captureStore.url(.processedVideo, for: id)
        if let thumbnail = await Self.videoThumbnail(url: output) {
            try? captureStore.write(thumbnail, as: .thumbnail, for: id)
        }
        do {
            try captureStore.update(updated)
            captures = captureStore.records
            try await PhotoLibrarySaver.saveVideo(url: output)
        } catch {
            alert = error.localizedDescription
            return false
        }
        return true
    }

    private static func videoThumbnail(url: URL) async -> Data? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        guard let result = try? await generator.image(at: .zero) else { return nil }
        return UIImage(cgImage: result.image).jpegData(compressionQuality: 0.8)
    }

    // MARK: Redevelop

    /// A photo can be redeveloped from its RAW, or from the camera's original image.
    func canRedevelop(_ record: CaptureRecord) -> Bool {
        if record.kind == .video { return captureStore.fileExists(.video, for: record.id) }
        return record.kind == .photo && (record.hasRAW || captureStore.fileExists(.original, for: record.id))
    }

    /// The RAW while it is kept, otherwise the camera's original image. Reads files; call off the main thread when possible.
    nonisolated static func redevelopSource(raw rawURL: URL, original originalURL: URL, hasRAW: Bool, exposureOffset: Double, imported: Bool) -> PhotoPipeline.Source? {
        if hasRAW, let raw = try? Data(contentsOf: rawURL) {
            return imported ? .importedRAW(raw) : .raw(raw, exposureOffset: exposureOffset)
        }
        if let original = try? Data(contentsOf: originalURL) { return .original(original) }
        return nil
    }

    func redevelopSource(for record: CaptureRecord) async -> PhotoPipeline.Source? {
        let rawURL = captureStore.url(.rawDNG, for: record.id)
        let originalURL = captureStore.url(.original, for: record.id)
        let hasRAW = record.hasRAW
        let offset = record.rawExposureOffset
        let imported = record.importedRAWExtension != nil
        let source = await Task.detached(priority: .userInitiated) { () -> PhotoPipeline.Source? in
            if record.pendingRAWCalibration == true, hasRAW, let data = try? Data(contentsOf: rawURL),
               let companion = try? Data(contentsOf: originalURL) {
                return .raw(data, exposureOffset: PhotoPipeline.rawExposureOffset(raw: data, processed: companion))
            }
            return Self.redevelopSource(raw: rawURL, original: originalURL, hasRAW: hasRAW, exposureOffset: offset, imported: imported)
        }.value
        if record.pendingRAWCalibration == true, case let .raw(_, value)? = source,
           var latest = captureStore.record(id: record.id) {
            latest.pendingRAWCalibration = nil
            latest.rawExposureOffset = value
            try? captureStore.update(latest)
            captures = captureStore.records
        }
        return source
    }

    /// Re-renders a stored photo with a different preset and push/pull, replacing the processed image.
    func redevelop(_ record: CaptureRecord, edit stored: PhotoEdit) async -> Bool {
        let edit = stored.effective()
        guard let preset = preset(id: edit.presetID),
              let source = await redevelopSource(for: record)
        else { return false }
        let look = await photoLook(for: preset, edit: edit)
        let aspect = record.photoEditingAspect
        let mirror = record.mirrored
        let orientation = record.orientation

        let developed = await Task.detached(priority: .userInitiated) {
            PhotoPipeline.redevelop(
                source: source,
                look: look,
                pushPull: edit.exposure,
                crop: edit.crop,
                aspect: aspect,
                mirror: mirror,
                frame: record.frame,
                label: preset.name,
                accentIndex: preset.accentIndex,
                orientation: orientation
            )
        }.value
        guard let developed else { return false }

        do {
            try captureStore.write(developed.heic, as: .processed, for: record.id)
            try captureStore.write(developed.thumbnail, as: .thumbnail, for: record.id)
            var updated = captureStore.record(id: record.id) ?? record
            stored.write(to: &updated, using: preset)
            try captureStore.update(updated)
            captures = captureStore.records
            try? await PhotoLibrarySaver.savePhoto(heicURL: captureStore.url(.processed, for: record.id), rawURL: nil)
            return true
        } catch {
            alert = error.localizedDescription
            return false
        }
    }

}
