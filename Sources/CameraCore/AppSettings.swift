import Foundation

public enum VideoResolution: String, CaseIterable, Codable, Sendable {
    case hd1080
    case uhd4K

    public var label: String {
        switch self {
        case .hd1080: "1080p"
        case .uhd4K: "4K"
        }
    }

    public var size: (width: Int, height: Int) {
        switch self {
        case .hd1080: (1920, 1080)
        case .uhd4K: (3840, 2160)
        }
    }
}

public enum VideoStabilization: String, CaseIterable, Codable, Sendable {
    case off
    /// Light correction with little delay in the viewfinder.
    case standard
    /// Strongest correction. The camera buffers frames, so the viewfinder lags a little.
    case cinematic

    public var label: String {
        switch self {
        case .off: "OFF"
        case .standard: "STANDARD"
        case .cinematic: "CINEMATIC"
        }
    }

    public var next: VideoStabilization {
        let all = VideoStabilization.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// An optional crop-based stop shown next to the real lenses.
public enum DigitalZoomStop: String, CaseIterable, Codable, Sendable {
    case none
    case x1_5
    case x2

    public var factor: Double? {
        switch self {
        case .none: nil
        case .x1_5: 1.5
        case .x2: 2.0
        }
    }

    public var label: String {
        switch self {
        case .none: "Off"
        case .x1_5: "1.5×"
        case .x2: "2×"
        }
    }
}

/// The GRAIN switch on the camera screen steps through these. The preset's grain is scaled by `multiplier`.
/// How strong a camera-screen effect is, as a share of the preset's own amount. Used by grain and halation.
public typealias EffectLevel = GrainLevel

public enum GrainLevel: String, CaseIterable, Codable, Sendable {
    case off
    case low
    case medium
    case high

    public var multiplier: Double {
        switch self {
        case .off: 0
        case .low: 0.5
        case .medium: 1
        case .high: 1.7
        }
    }

    public var label: String {
        switch self {
        case .off: "OFF"
        case .low: "LOW"
        case .medium: "MED"
        case .high: "HIGH"
        }
    }

    public var next: GrainLevel {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// Which RAW the camera keeps. ProRAW is Apple's merged, tone-mapped DNG; Bayer is the single sensor frame,
/// flatter and noisier, closer to a classic camera RAW.
public enum RAWFormat: String, CaseIterable, Codable, Sendable {
    case proRAW
    case bayer

    public var label: String {
        switch self {
        case .proRAW: "ProRAW"
        case .bayer: "Bayer RAW"
        }
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var selectedPresetID = "preset-1"
    public var lastCaptureMode: CaptureMode = .photo
    public var aspect: AspectOption = .ratio4x3
    public var flash: FlashMode = .off
    public var timer: TimerOption = .off

    public var isGridEnabled = true
    public var isLevelEnabled = false
    public var mirrorFrontCamera = true
    public var capturesRAW = true
    /// Photos are developed from this RAW when one is captured (flash off).
    public var rawFormat: RAWFormat = .proRAW
    public var savesLocation = true
    public var digitalZoomStop: DigitalZoomStop = .none
    /// Quick toggles on the camera screen. The amounts come from the selected preset.
    public var grainLevel: GrainLevel = .medium
    /// Grain on at any level. Setting it on restores the preset's own amount.
    public var grainEnabled: Bool {
        get { grainLevel != .off }
        set { grainLevel = newValue ? (grainLevel == .off ? .medium : grainLevel) : .off }
    }
    public var halationLevel: EffectLevel = .medium
    /// Halation on at any level.
    public var halationEnabled: Bool {
        get { halationLevel != .off }
        set { halationLevel = newValue ? (halationLevel == .off ? .medium : halationLevel) : .off }
    }
    /// Photo border with the preset name. Off by default.
    public var frame: FrameStyle = .off
    /// Volume buttons take a photo while the camera is on screen. Off by default.
    public var volumeShutter = false
    /// The photo size. 12 MP by default.
    public var photoResolution: PhotoResolution = .mp12

    public var videoResolution: VideoResolution = .hd1080
    public var videoOpenGate = false
    public var videoFPS = 30
    public var videoBitrate: VideoBitrate = .automatic
    public var photoCaptureQuality: PhotoCaptureQuality = .balanced
    public var underwaterRevision = 0
    public var underwaterClipping = false
    public var videoStabilization: VideoStabilization = .standard
    public var appleLogVideo = true
    /// Record Apple Log 2 instead of Apple Log where the iPhone has it (iPhone 17 Pro, iOS 26). Apple Log LUTs are
    /// used through an exact Log 2 → Log conversion (`AppleLog.forLog2`).
    public var appleLog2 = false
    /// With Apple Log on: the look goes into the recording as it is shot. Off, the Log frames are recorded flat,
    /// the Log file is saved to Photos, and the preset is applied later in the gallery's Redevelop.
    public var instantGrade = true
    /// Video only: exposure held on the 180° shutter with ISO doing the work, handing over to the camera's
    /// own auto exposure when the light is out of reach (see `MotionExposure`). On by default.
    public var autoMotion = true
    /// The back cameras run one at a time, each lens as a camera of its own, instead of as the combined camera that
    /// switches lenses itself. Steadier (nothing switches behind the user's back), but lenses change by swapping
    /// cameras, without the smooth zoom.
    public var separateCameras = false
    /// The combined back camera may hop to the ultra wide for close subjects (macro) by itself. Off by default:
    /// lenses then change only when the zoom does.
    public var autoMacro = false

    // Pro tools, under PRO in the options shade. Drawn on the viewfinder only.
    public var zebra = false
    public var focusPeaking = false
    public var falseColor = false
    public var histogram = false
    public var waveform = false
    /// Video: exposure and white balance stay as they were when recording started.
    public var lockExposureWhileRecording = false
    public var lockWhiteBalanceWhileRecording = false
    /// White balance held at this colour temperature; nil lets the camera pick it.
    public var whiteBalanceKelvin: Int?
    /// Green (negative) to magenta (positive), with a fixed colour temperature.
    public var whiteBalanceTint = 0
    /// Bumped when defaults change; older files adopt the new defaults once.
    /// Legacy switch kept for settings compatibility. RCamera now always uses the held-shutter loop;
    /// RWater disables AutoMotion entirely through `UnderwaterProfile`.
    public var motionHoldsShutter = false
    /// Buttons of an underwater housing paired as a Bluetooth keyboard drive the camera (`HousingRemote`).
    public var housingKeys = true
    /// Apple Log under AutoMotion is exposed this many stops to the right of the camera's target (ETTR),
    /// taken back while highlights clip. 0 exposes as the camera meters.
    public var logETTR = 0.7
    public static let logETTRChoices: [Double] = [0, 0.3, 0.7, 1.0, 1.5]
    public var revision = AppSettings.currentRevision

    public static let currentRevision = 2

    public init() {}

    public var videoFormat: VideoFormat {
        let size = videoResolution.size
        return VideoFormat(width: size.width, height: size.height, fps: videoFPS, openGate: videoOpenGate)
    }

    enum CodingKeys: String, CodingKey {
        case selectedPresetID, lastCaptureMode, aspect, flash, timer
        case isGridEnabled, isLevelEnabled, mirrorFrontCamera, capturesRAW, rawFormat, savesLocation, digitalZoomStop
        case grainLevel, halationLevel, frame, volumeShutter, photoResolution
        case videoResolution, videoOpenGate, videoFPS, videoStabilization, appleLogVideo, appleLog2, instantGrade, autoMotion, separateCameras, autoMacro, revision
        case zebra, focusPeaking, falseColor, histogram, waveform, lockExposureWhileRecording, lockWhiteBalanceWhileRecording
        case whiteBalanceKelvin, whiteBalanceTint
        case housingKeys, logETTR, motionHoldsShutter, videoBitrate, photoCaptureQuality, underwaterRevision, underwaterClipping
    }

    /// Keys older settings files used.
    enum LegacyKeys: String, CodingKey {
        case grainEnabled, halationEnabled
    }

    /// Missing or unreadable keys keep their defaults, so older settings files keep working.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        selectedPresetID = (try? c.decode(String.self, forKey: .selectedPresetID)) ?? selectedPresetID
        lastCaptureMode = (try? c.decode(CaptureMode.self, forKey: .lastCaptureMode)) ?? lastCaptureMode
        aspect = (try? c.decode(AspectOption.self, forKey: .aspect)) ?? aspect
        flash = (try? c.decode(FlashMode.self, forKey: .flash)) ?? flash
        timer = (try? c.decode(TimerOption.self, forKey: .timer)) ?? timer
        isGridEnabled = (try? c.decode(Bool.self, forKey: .isGridEnabled)) ?? isGridEnabled
        isLevelEnabled = (try? c.decode(Bool.self, forKey: .isLevelEnabled)) ?? isLevelEnabled
        mirrorFrontCamera = (try? c.decode(Bool.self, forKey: .mirrorFrontCamera)) ?? mirrorFrontCamera
        capturesRAW = (try? c.decode(Bool.self, forKey: .capturesRAW)) ?? capturesRAW
        rawFormat = (try? c.decode(RAWFormat.self, forKey: .rawFormat)) ?? rawFormat
        savesLocation = (try? c.decode(Bool.self, forKey: .savesLocation)) ?? savesLocation
        digitalZoomStop = (try? c.decode(DigitalZoomStop.self, forKey: .digitalZoomStop)) ?? digitalZoomStop
        if let level = try? c.decode(GrainLevel.self, forKey: .grainLevel) {
            grainLevel = level
        } else if let legacy = try? decoder.container(keyedBy: LegacyKeys.self).decode(Bool.self, forKey: .grainEnabled) {
            grainLevel = legacy ? .medium : .off
        }
        if let level = try? c.decode(EffectLevel.self, forKey: .halationLevel) {
            halationLevel = level
        } else if let legacy = try? decoder.container(keyedBy: LegacyKeys.self).decode(Bool.self, forKey: .halationEnabled) {
            halationLevel = legacy ? .medium : .off
        }
        frame = (try? c.decode(FrameStyle.self, forKey: .frame)) ?? frame
        volumeShutter = (try? c.decode(Bool.self, forKey: .volumeShutter)) ?? volumeShutter
        photoResolution = (try? c.decode(PhotoResolution.self, forKey: .photoResolution)) ?? photoResolution
        videoResolution = (try? c.decode(VideoResolution.self, forKey: .videoResolution)) ?? videoResolution
        videoOpenGate = (try? c.decode(Bool.self, forKey: .videoOpenGate)) ?? videoOpenGate
        videoFPS = (try? c.decode(Int.self, forKey: .videoFPS)) ?? videoFPS
        videoBitrate = (try? c.decode(VideoBitrate.self, forKey: .videoBitrate)) ?? videoBitrate
        photoCaptureQuality = (try? c.decode(PhotoCaptureQuality.self, forKey: .photoCaptureQuality)) ?? photoCaptureQuality
        underwaterRevision = (try? c.decode(Int.self, forKey: .underwaterRevision)) ?? underwaterRevision
        underwaterClipping = (try? c.decode(Bool.self, forKey: .underwaterClipping)) ?? underwaterClipping
        appleLogVideo = (try? c.decode(Bool.self, forKey: .appleLogVideo)) ?? appleLogVideo
        appleLog2 = (try? c.decode(Bool.self, forKey: .appleLog2)) ?? appleLog2
        instantGrade = (try? c.decode(Bool.self, forKey: .instantGrade)) ?? instantGrade
        // The earlier cine exposure switch is not carried over: AutoMotion replaces it and starts on.
        autoMotion = (try? c.decode(Bool.self, forKey: .autoMotion)) ?? autoMotion
        separateCameras = (try? c.decode(Bool.self, forKey: .separateCameras)) ?? separateCameras
        autoMacro = (try? c.decode(Bool.self, forKey: .autoMacro)) ?? autoMacro
        zebra = (try? c.decode(Bool.self, forKey: .zebra)) ?? zebra
        focusPeaking = (try? c.decode(Bool.self, forKey: .focusPeaking)) ?? focusPeaking
        falseColor = (try? c.decode(Bool.self, forKey: .falseColor)) ?? falseColor
        histogram = (try? c.decode(Bool.self, forKey: .histogram)) ?? histogram
        waveform = (try? c.decode(Bool.self, forKey: .waveform)) ?? waveform
        lockExposureWhileRecording = (try? c.decode(Bool.self, forKey: .lockExposureWhileRecording)) ?? lockExposureWhileRecording
        lockWhiteBalanceWhileRecording = (try? c.decode(Bool.self, forKey: .lockWhiteBalanceWhileRecording)) ?? lockWhiteBalanceWhileRecording
        whiteBalanceKelvin = (try? c.decode(Int?.self, forKey: .whiteBalanceKelvin)) ?? nil
        whiteBalanceTint = (try? c.decode(Int.self, forKey: .whiteBalanceTint)) ?? whiteBalanceTint
        housingKeys = (try? c.decode(Bool.self, forKey: .housingKeys)) ?? housingKeys
        motionHoldsShutter = (try? c.decode(Bool.self, forKey: .motionHoldsShutter)) ?? motionHoldsShutter
        logETTR = min(max((try? c.decode(Double.self, forKey: .logETTR)) ?? logETTR, 0), 1.5)
        revision = (try? c.decode(Int.self, forKey: .revision)) ?? 0
        if let stabilization = try? c.decode(VideoStabilization.self, forKey: .videoStabilization) {
            videoStabilization = stabilization
        } else if let legacy = try? c.decode(Bool.self, forKey: .videoStabilization) {
            videoStabilization = legacy ? .standard : .off
        }
        if revision < 2 {
            // Apple Log became the default for video in revision 2.
            appleLogVideo = true
        }
        revision = Self.currentRevision
    }
}

public final class SettingsStore {
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() -> AppSettings {
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data)
        else { return AppSettings() }
        return settings
    }

    public func save(_ settings: AppSettings) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(settings).write(to: url, options: .atomic)
    }
}
