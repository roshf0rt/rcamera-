import Foundation

/// RWater's small, fixed catalogue. No grain, overlays or adjustable film simulation.
public enum UnderwaterProfile {
    public static let revision = 6
    public static let frameRateChoices = [24, 25, 30, 50, 60, 120, 240]
    public static let originalPreset = Preset(id: "rwater-original", name: "Original", accentIndex: 0)
    public static let looks: [(id: String, name: String)] = [
        ("video-natural", "Natural"), ("preset-3", "Clear"), ("preset-1", "JaneSu"),
        ("preset-10", "Velvet"), ("preset-9", "Solstice"),
        ("video-film03", "Film 03"), ("video-sanda", "Sanda"),
    ]

    public static var presets: [Preset] {
        looks.enumerated().map { index, look in
            Preset(id: look.id, name: look.name, accentIndex: index)
        }
    }

    /// Old builds committed the format preference before opening the camera. Back out once on
    /// upgrade or after an interrupted attempt, while keeping the user's Log and photo settings.
    @discardableResult
    public static func recoverLogOpenGate(_ settings: inout AppSettings, interrupted: Bool) -> Bool {
        guard settings.appleLogVideo, settings.videoOpenGate,
              interrupted || settings.underwaterRevision < 5 else { return false }
        settings.videoOpenGate = false
        return true
    }

    /// Adopt defaults once, retain recording choices, and keep native photo quality and lens handoffs.
    /// Run on load and on edits: old RWater settings cannot turn AutoMotion back on.
    public static func prepare(_ settings: inout AppSettings) {
        if settings.underwaterRevision < 1 {
            settings.selectedPresetID = looks[0].id
            settings.videoResolution = .hd1080
            settings.videoFPS = 30
            settings.appleLogVideo = false
            settings.instantGrade = false
            settings.photoResolution = .mp12
            settings.photoCaptureQuality = .balanced
        }
        if settings.underwaterRevision < 4 {
            settings.capturesRAW = false
            settings.photoCaptureQuality = .balanced
        }
        if settings.underwaterRevision < 6 { settings.rawFormat = .bayer }
        settings.underwaterRevision = revision
        settings.instantGrade = false
        settings.digitalZoomStop = .x2
        settings.autoMotion = false
        settings.motionHoldsShutter = false
        settings.logETTR = 0
        settings.appleLog2 = false
        settings.separateCameras = false
        settings.autoMacro = false
        settings.grainLevel = .off
        settings.halationLevel = .off
        settings.frame = .off
        settings.aspect = .ratio4x3
        settings.flash = .off
        settings.timer = .off
        settings.savesLocation = false
        settings.volumeShutter = true
        settings.housingKeys = true
        settings.zebra = false
        settings.focusPeaking = false
        settings.falseColor = false
        settings.histogram = false
        settings.waveform = false
        settings.lockExposureWhileRecording = false
        settings.lockWhiteBalanceWhileRecording = false
        settings.whiteBalanceKelvin = nil
        settings.whiteBalanceTint = 0
        if !looks.contains(where: { $0.id == settings.selectedPresetID }) {
            settings.selectedPresetID = looks[0].id
        }
    }

    /// Keep the native multi-lens camera whenever it can satisfy the requested capture, so lens changes
    /// do not replace the session input. Fall back only for a real capability gap (Log, FPS, or 48 MP).
    public static func needsPhysicalCamera(mode: CaptureMode, format: VideoFormat, appleLog: Bool,
                                           photoResolution: PhotoResolution, virtualFormats: [FormatDescriptor]) -> Bool {
        guard !virtualFormats.isEmpty else { return true }
        let photo = FormatChooser.underwaterPhotoFormat(virtualFormats, resolution: photoResolution)
        if mode == .photo {
            guard let photo else { return true }
            if photoResolution == .mp24 { return !photo.photoPixelCounts.contains(photoResolution.pixelLimit ?? 0) }
            return photoResolution == .mp48 && photo.maxPhotoPixels < 30_000_000
        }
        if format.openGate {
            return FormatChooser.openGateFormat(virtualFormats, fps: format.fps, appleLog: appleLog) == nil
        }
        guard let choice = FormatChooser.videoFormat(virtualFormats, width: format.width, fps: format.fps, appleLog: appleLog, photo: photo) else { return true }
        return appleLog && !choice.appleLog
    }

    /// Preserve a supported choice; otherwise prefer a lower available frame rate.
    public static func supportedFPS(_ requested: Int, available: [Int]) -> Int {
        let rates = available.filter { $0 > 0 }.sorted()
        if rates.contains(requested) { return requested }
        return rates.last(where: { $0 <= requested }) ?? rates.first ?? 30
    }

    public static func openGateRates(_ formats: [FormatDescriptor], appleLog: Bool) -> [Int] {
        let native = FormatChooser.openGateFormats(formats).filter {
            !appleLog || $0.supportsAppleLog || $0.supportsAppleLog2
        }
        return frameRateChoices.filter { fps in native.contains { $0.supports(fps: fps) } }
    }

    public static func openGateChoice(_ formats: [FormatDescriptor], fps: Int, appleLog: Bool) -> VideoFormat? {
        let rates = openGateRates(formats, appleLog: appleLog)
        guard !rates.isEmpty else { return nil }
        let rate = supportedFPS(fps, available: rates)
        guard let format = FormatChooser.openGateFormat(formats, fps: rate, appleLog: appleLog) else { return nil }
        return VideoFormat(width: format.width, height: format.height, fps: rate, openGate: true)
    }

    public static func draggedZoom(from start: Double, travel: Double) -> Double {
        start * pow(2, travel / 145)
    }

    public static func photoQuality(for settings: AppSettings) -> PhotoCaptureQuality {
        settings.photoResolution == .mp12 ? settings.photoCaptureQuality : .quality
    }

    public static func photoResolution(for settings: AppSettings) -> PhotoResolution {
        guard settings.capturesRAW else { return settings.photoResolution }
        return settings.rawFormat == .proRAW && settings.photoResolution == .mp48 ? .mp48 : .mp12
    }
}

public enum UnderwaterPhotoFormat: String, CaseIterable, Sendable {
    case heif, bayer, proRAW

    public init(settings: AppSettings) {
        self = settings.capturesRAW ? (settings.rawFormat == .proRAW ? .proRAW : .bayer) : .heif
    }

    public var label: String {
        switch self {
        case .heif: "HEIF"
        case .bayer: "Bayer RAW"
        case .proRAW: "Apple ProRAW"
        }
    }

    public func select(in settings: inout AppSettings) {
        settings.capturesRAW = self != .heif
        if self != .heif { settings.rawFormat = self == .proRAW ? .proRAW : .bayer }
    }
}

public struct UnderwaterPhotoEdit: Codable, Equatable, Sendable {
    public enum Development: String, CaseIterable, Codable, Hashable, Sendable {
        case apple, matchedRAW, defaultRAW, neutralRAW

        public var label: String {
            switch self {
            case .apple: "Камера Apple"
            case .matchedRAW: "RAW по яркости HEIF"
            case .defaultRAW: "Стандартный RAW"
            case .neutralRAW: "Нейтральный RAW"
            }
        }
    }

    public var development: Development
    public var filterAmount: Double

    public init(development: Development, filterAmount: Double = 1) {
        self.development = development
        self.filterAmount = filterAmount
    }
}
