import Foundation

/// RWater's small, fixed catalogue. No grain, overlays or adjustable film simulation.
public enum UnderwaterProfile {
    public static let revision = 2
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

    /// Adopt the fast profile once, then retain the user's quality and recording choices.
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
        settings.underwaterRevision = revision
        settings.instantGrade = false
        settings.photoCaptureQuality = .balanced
        settings.digitalZoomStop = .x2
        settings.autoMotion = false
        settings.motionHoldsShutter = false
        settings.logETTR = 0
        settings.appleLog2 = false
        settings.capturesRAW = false
        settings.separateCameras = true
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
        if settings.photoResolution == .mp48, settings.photoCaptureQuality == .speed {
            settings.photoCaptureQuality = .balanced
        }
    }

    /// Preserve a supported choice; otherwise prefer a lower available frame rate.
    public static func supportedFPS(_ requested: Int, available: [Int]) -> Int {
        let rates = available.filter { $0 > 0 }.sorted()
        if rates.contains(requested) { return requested }
        return rates.last(where: { $0 <= requested }) ?? rates.first ?? 30
    }
}
