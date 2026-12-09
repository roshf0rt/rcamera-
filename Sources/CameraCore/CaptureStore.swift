import Foundation

public enum CaptureKind: String, Codable, Sendable {
    case photo
    case video
}

public enum CaptureFile: String, Sendable {
    case rawDNG = "original.dng"
    /// The camera's own image before the preset, kept when there is no RAW so the photo can still be redeveloped.
    case original = "original.heic"
    case processed = "processed.heic"
    case thumbnail = "thumb.jpg"
    /// The video as recorded: flat Apple Log when the record is `logVideo`, otherwise the graded video.
    case video = "video.mov"
    /// A Log video graded with its preset; Redevelop writes it again.
    case processedVideo = "processed.mov"
}

public struct CaptureRecord: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var date: Date
    public var kind: CaptureKind
    public var presetID: String
    /// Push/pull applied when the RAW was last developed.
    public var evPushPull: Double
    public var aspect: AspectOption
    public var hasRAW: Bool
    public var placeName: String?
    public var isFavorite: Bool
    /// EV offset that makes a developed RAW match the camera's own processed image in brightness.
    public var rawExposureOffset: Double
    public var prefersNativeRAWExposure: Bool?
    /// Capture-time DNG format. Earlier RWater records with RAW used Bayer.
    public var capturedRAWFormat: RAWFormat?
    public var underwaterPhotoEdit: UnderwaterPhotoEdit?
    /// Front-camera photo saved mirrored; redevelop mirrors it again.
    public var mirrored: Bool
    /// How much film grain and halation the saved image has. Redevelop can change them.
    public var grainLevel: GrainLevel
    public var halationLevel: EffectLevel
    public var grainEnabled: Bool { grainLevel != .off }
    public var halationEnabled: Bool { halationLevel != .off }
    /// Border the saved photo was made with. Redevelop keeps it.
    public var frame: FrameStyle
    /// How the phone was held; the saved photo is turned to match, and Redevelop turns it again.
    public var orientation: DeviceOrientation
    /// Recorded as flat Apple Log: the file is ungraded and is graded into `processedVideo`.
    public var logVideo: Bool
    /// The flat file is Apple Log 2 rather than Apple Log, so grading converts it first (`AppleLog.forLog2`).
    public var logVersion2: Bool
    /// Shadows moved in Redevelop, -1 (down) to 1 (up), 0 for none; see `ShadowLift`.
    public var shadowLift: Double
    /// Grain and halation set finely in Redevelop. Nil: `grainLevel` and `halationLevel` decide.
    public var texture: PhotoTexture?
    /// ARRI photos: the Crossover mix they were shot or redeveloped with (`ArriLook`). Nil: the preset's.
    public var crossover: Double?
    /// Photos asset that holds the final image from RWater's deferred capture.
    public var deferredPhotoID: String?

    /// The fine texture, or the one the levels stand for.
    public var resolvedTexture: PhotoTexture { texture ?? PhotoTexture(grain: grainLevel, halation: halationLevel) }

    public init(
        id: UUID = UUID(),
        date: Date = Date(),
        kind: CaptureKind,
        presetID: String,
        evPushPull: Double = 0,
        aspect: AspectOption = .ratio4x3,
        hasRAW: Bool = false,
        placeName: String? = nil,
        isFavorite: Bool = false,
        rawExposureOffset: Double = 0,
        mirrored: Bool = false,
        frame: FrameStyle = .off,
        grainLevel: GrainLevel = .medium,
        halationLevel: EffectLevel = .medium,
        orientation: DeviceOrientation = .portrait,
        shadowLift: Double = 0,
        logVideo: Bool = false,
        logVersion2: Bool = false,
        texture: PhotoTexture? = nil,
        crossover: Double? = nil,
        deferredPhotoID: String? = nil
    ) {
        self.id = id
        self.date = date
        self.kind = kind
        self.presetID = presetID
        self.evPushPull = evPushPull
        self.aspect = aspect
        self.hasRAW = hasRAW
        self.placeName = placeName
        self.isFavorite = isFavorite
        self.rawExposureOffset = rawExposureOffset
        self.mirrored = mirrored
        self.frame = frame
        self.grainLevel = grainLevel
        self.halationLevel = halationLevel
        self.orientation = orientation
        self.shadowLift = shadowLift
        self.logVideo = logVideo
        self.logVersion2 = logVersion2
        self.texture = texture
        self.crossover = crossover
        self.deferredPhotoID = deferredPhotoID
    }

    enum CodingKeys: String, CodingKey {
        case id, date, kind, presetID, evPushPull, aspect, hasRAW, placeName, isFavorite, rawExposureOffset, mirrored, frame
        case grainLevel, halationLevel, grainEnabled, halationEnabled, orientation, shadowLift, logVideo
        case texture, crossover, logVersion2, deferredPhotoID, prefersNativeRAWExposure, capturedRAWFormat, underwaterPhotoEdit
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(date, forKey: .date)
        try c.encode(kind, forKey: .kind)
        try c.encode(presetID, forKey: .presetID)
        try c.encode(evPushPull, forKey: .evPushPull)
        try c.encode(aspect, forKey: .aspect)
        try c.encode(hasRAW, forKey: .hasRAW)
        try c.encodeIfPresent(placeName, forKey: .placeName)
        try c.encode(isFavorite, forKey: .isFavorite)
        try c.encode(rawExposureOffset, forKey: .rawExposureOffset)
        try c.encodeIfPresent(prefersNativeRAWExposure, forKey: .prefersNativeRAWExposure)
        try c.encodeIfPresent(capturedRAWFormat, forKey: .capturedRAWFormat)
        try c.encodeIfPresent(underwaterPhotoEdit, forKey: .underwaterPhotoEdit)
        try c.encode(mirrored, forKey: .mirrored)
        try c.encode(frame, forKey: .frame)
        try c.encode(grainLevel, forKey: .grainLevel)
        try c.encode(halationLevel, forKey: .halationLevel)
        try c.encode(orientation, forKey: .orientation)
        try c.encode(shadowLift, forKey: .shadowLift)
        try c.encode(logVideo, forKey: .logVideo)
        try c.encode(logVersion2, forKey: .logVersion2)
        try c.encodeIfPresent(texture, forKey: .texture)
        try c.encodeIfPresent(crossover, forKey: .crossover)
        try c.encodeIfPresent(deferredPhotoID, forKey: .deferredPhotoID)
    }

    /// Index files from earlier releases lack newer keys; they keep their captures.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        date = try c.decode(Date.self, forKey: .date)
        kind = try c.decode(CaptureKind.self, forKey: .kind)
        presetID = try c.decode(String.self, forKey: .presetID)
        evPushPull = (try? c.decode(Double.self, forKey: .evPushPull)) ?? 0
        aspect = (try? c.decode(AspectOption.self, forKey: .aspect)) ?? .ratio4x3
        hasRAW = (try? c.decode(Bool.self, forKey: .hasRAW)) ?? false
        placeName = try? c.decode(String?.self, forKey: .placeName)
        isFavorite = (try? c.decode(Bool.self, forKey: .isFavorite)) ?? false
        rawExposureOffset = (try? c.decode(Double.self, forKey: .rawExposureOffset)) ?? 0
        prefersNativeRAWExposure = try? c.decode(Bool.self, forKey: .prefersNativeRAWExposure)
        capturedRAWFormat = try? c.decode(RAWFormat.self, forKey: .capturedRAWFormat)
        underwaterPhotoEdit = try? c.decode(UnderwaterPhotoEdit.self, forKey: .underwaterPhotoEdit)
        mirrored = (try? c.decode(Bool.self, forKey: .mirrored)) ?? false
        frame = (try? c.decode(FrameStyle.self, forKey: .frame)) ?? .off
        // Earlier index files only know on or off.
        grainLevel = (try? c.decode(GrainLevel.self, forKey: .grainLevel))
            ?? ((try? c.decode(Bool.self, forKey: .grainEnabled)) ?? true ? .medium : .off)
        halationLevel = (try? c.decode(EffectLevel.self, forKey: .halationLevel))
            ?? ((try? c.decode(Bool.self, forKey: .halationEnabled)) ?? true ? .medium : .off)
        orientation = (try? c.decode(DeviceOrientation.self, forKey: .orientation)) ?? .portrait
        shadowLift = (try? c.decode(Double.self, forKey: .shadowLift)) ?? 0
        logVideo = (try? c.decode(Bool.self, forKey: .logVideo)) ?? false
        logVersion2 = (try? c.decode(Bool.self, forKey: .logVersion2)) ?? false
        texture = try? c.decodeIfPresent(PhotoTexture.self, forKey: .texture)
        crossover = try? c.decodeIfPresent(Double.self, forKey: .crossover)
        deferredPhotoID = try c.decodeIfPresent(String.self, forKey: .deferredPhotoID)
    }
}

/// A photo's grain and halation as Redevelop sets them, after yCam's Texture panel: grain amount and size,
/// halation on or off, how strong, and of which kind.
///
/// Photochemical halation is the film's own: red light scattered back through the emulsion (the preset's
/// halation). Optical is a lens glow: neutral, around every bright area (the bloom regulator).
public struct PhotoTexture: Codable, Equatable, Hashable, Sendable {
    public enum Halation: String, Codable, CaseIterable, Sendable {
        case photochemical
        case optical

        public var label: String {
            switch self {
            case .photochemical: "Photochemical"
            case .optical: "Optical"
            }
        }
    }

    /// Range of the amounts: times the preset's own grain or halation.
    public static let amountRange: ClosedRange<Double> = 0 ... 2
    /// Range of the grain size, as the film speeds set it (`LookAdjustments.grainSize`).
    public static let sizeRange: ClosedRange<Double> = 1 ... 4

    /// Times the preset's grain.
    public var grainAmount: Double
    /// Grain size; nil keeps the preset's.
    public var grainSize: Double?
    public var halationOn: Bool
    /// Times the preset's halation.
    public var halationAmount: Double
    public var halation: Halation

    public init(grainAmount: Double = 1, grainSize: Double? = nil, halationOn: Bool = true, halationAmount: Double = 1, halation: Halation = .photochemical) {
        self.grainAmount = grainAmount
        self.grainSize = grainSize
        self.halationOn = halationOn
        self.halationAmount = halationAmount
        self.halation = halation
    }

    /// The texture the camera-screen levels stand for.
    public init(grain: GrainLevel, halation: EffectLevel) {
        self.init(
            grainAmount: grain.multiplier,
            halationOn: halation != .off,
            halationAmount: halation == .off ? 1 : halation.multiplier
        )
    }

    /// Grain and halation strength for a look whose preset has `grain` and `halation`, with `adjustments`
    /// taking the grain size and, for optical halation, the glow.
    public func resolve(grain: Double, halation: Double, adjustments: inout LookAdjustments) -> (grain: Double, halation: Double) {
        let amount = min(max(grainAmount, Self.amountRange.lowerBound), Self.amountRange.upperBound)
        if let grainSize {
            adjustments.grainSize = min(max(grainSize, Self.sizeRange.lowerBound), Self.sizeRange.upperBound)
        }
        let resolvedGrain = min(1, grain * amount)
        guard halationOn else { return (resolvedGrain, 0) }
        let strength = halation * min(max(halationAmount, Self.amountRange.lowerBound), Self.amountRange.upperBound)
        switch self.halation {
        case .photochemical:
            return (resolvedGrain, strength)
        case .optical:
            adjustments.bloom = min(1, max(adjustments.bloom, strength))
            return (resolvedGrain, 0)
        }
    }

    /// The camera-screen level closest to this grain, kept on the record for what reads the levels.
    public var nearestGrainLevel: GrainLevel {
        GrainLevel.allCases.min { abs($0.multiplier - grainAmount) < abs($1.multiplier - grainAmount) } ?? .medium
    }

    public var nearestHalationLevel: EffectLevel {
        guard halationOn else { return .off }
        let levels = EffectLevel.allCases.filter { $0 != .off }
        return levels.min { abs($0.multiplier - halationAmount) < abs($1.multiplier - halationAmount) } ?? .medium
    }
}

/// Moving the shadows afterwards, in Redevelop: the one use of the dynamic-range curve that is left. The camera
/// has no such control; a photo whose shadows came out too dark is pulled up here, one whose shadows are too
/// milky is pushed down.
public enum ShadowLift {
    /// The `LookAdjustments.dynamicRange` for `lift`: -1 (shadows down, an S-curve), 0 (none), 1 (shadows up,
    /// highlights eased under white).
    public static func dynamicRange(for lift: Double) -> Double {
        let lift = min(max(lift, -1), 1)
        return lift >= 0 ? 1 + 0.5 * lift : 1 + 0.75 * lift
    }
}

/// Captures on disk: one folder per capture plus a JSON index. RAW files expire after
/// `rawRetentionDays`.
public final class CaptureStore {
    public static let rawRetentionDays = 30

    /// Newest first.
    public private(set) var records: [CaptureRecord]

    private let directory: URL
    private let fileManager: FileManager
    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    public init(directory: URL, fileManager: FileManager = .default) throws {
        self.directory = directory
        self.fileManager = fileManager
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: directory.appendingPathComponent("index.json")),
           let saved = try? decoder.decode([CaptureRecord].self, from: data) {
            records = saved.sorted { $0.date > $1.date }
        } else {
            records = []
        }
    }

    public func folder(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func url(_ file: CaptureFile, for id: UUID) -> URL {
        folder(for: id).appendingPathComponent(file.rawValue)
    }

    public func fileExists(_ file: CaptureFile, for id: UUID) -> Bool {
        fileManager.fileExists(atPath: url(file, for: id).path)
    }

    public func record(id: UUID) -> CaptureRecord? {
        records.first { $0.id == id }
    }

    /// Writes `data` into the capture folder, creating the folder when needed.
    public func write(_ data: Data, as file: CaptureFile, for id: UUID) throws {
        try fileManager.createDirectory(at: folder(for: id), withIntermediateDirectories: true)
        try data.write(to: url(file, for: id), options: .atomic)
    }

    public func add(_ record: CaptureRecord) throws {
        records.insert(record, at: 0)
        records.sort { $0.date > $1.date }
        try saveIndex()
    }

    public func update(_ record: CaptureRecord) throws {
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        records[index] = record
        try saveIndex()
    }

    public func remove(id: UUID) throws {
        records.removeAll { $0.id == id }
        if fileManager.fileExists(atPath: folder(for: id).path) {
            try fileManager.removeItem(at: folder(for: id))
        }
        try saveIndex()
    }

    /// Deletes RAW files older than the retention window. Returns the affected capture ids.
    @discardableResult
    public func purgeExpiredRAW(now: Date = Date()) throws -> [UUID] {
        var purged: [UUID] = []
        for index in records.indices where records[index].hasRAW {
            if daysUntilRAWExpires(records[index], now: now) <= 0 {
                let url = self.url(.rawDNG, for: records[index].id)
                if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
                records[index].hasRAW = false
                purged.append(records[index].id)
            }
        }
        if !purged.isEmpty { try saveIndex() }
        return purged
    }

    /// A capture's RAW file on disk and what it takes.
    public struct RAWFile: Identifiable, Equatable, Sendable {
        public var id: UUID
        public var date: Date
        public var bytes: Int64
    }

    /// The RAW files that are on disk, newest first, with their sizes.
    public func rawFiles() -> [RAWFile] {
        records.compactMap { record in
            guard record.hasRAW else { return nil }
            let path = url(.rawDNG, for: record.id).path
            guard let size = (try? fileManager.attributesOfItem(atPath: path))?[.size] as? NSNumber else { return nil }
            return RAWFile(id: record.id, date: record.date, bytes: size.int64Value)
        }
    }

    /// Deletes the RAW files of `ids` (every RAW when nil); the photos stay. Returns the bytes freed.
    @discardableResult
    public func removeRAW(ids: Set<UUID>? = nil) throws -> Int64 {
        var freed: Int64 = 0
        var changed = false
        for index in records.indices where records[index].hasRAW && (ids?.contains(records[index].id) ?? true) {
            let url = self.url(.rawDNG, for: records[index].id)
            if let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber { freed += size.int64Value }
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
            records[index].hasRAW = false
            changed = true
        }
        if changed { try saveIndex() }
        return freed
    }

    public func daysUntilRAWExpires(_ record: CaptureRecord, now: Date = Date()) -> Int {
        let expiry = record.date.addingTimeInterval(TimeInterval(Self.rawRetentionDays) * 86_400)
        return Int((expiry.timeIntervalSince(now) / 86_400).rounded(.up))
    }

    private func saveIndex() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(records).write(to: indexURL, options: .atomic)
    }
}
