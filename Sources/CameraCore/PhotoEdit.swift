import Foundation

/// Independent switches preserve their slider values across undo and reopening.
public enum EditEffect: String, Codable, Hashable, Sendable {
    case exposure, blackPoint, contrast, pivot, shadows, highlights
    case variance, saturation, monochrome, crossover
    case grain, grainSize, halation, bloom, crop, look, trim, audio

    public static let light: Set<Self> = [.exposure, .blackPoint, .contrast, .pivot, .shadows, .highlights]
    public static let color: Set<Self> = [.variance, .saturation, .monochrome, .crossover]
    public static let texture: Set<Self> = [.grain, .grainSize, .halation, .bloom]
}

/// A stack of edits for one capture. Geometry and source exposure never travel with a preset.
public struct PhotoEdit: Equatable, Sendable {
    public var disabled = Set<EditEffect>()
    public var presetID = ""
    public var flashFillEV = 0.0
    public var exposure = 0.0
    public var texture = PhotoTexture()
    public var crossover = 0.0
    public var grade = EditorGrade()
    public var strength = 1.0
    public var bloom = 0.0
    public var videoInput: AppSettings.VideoProfile = .standard
    public var trim = VideoTrim()
    public var crop = PhotoCrop()
    public var legacyShadows = 0.0

    public init() {}

    public init(record: CaptureRecord, preset: Preset) {
        disabled = record.disabledEffects
        presetID = record.presetID
        flashFillEV = record.flashFillEV ?? 0
        exposure = record.evPushPull
        texture = record.resolvedTexture
        crossover = record.crossover ?? preset.adjustments.crossover
        grade = record.editorGrade ?? preset.adjustments.editor
        strength = record.lutStrength ?? preset.adjustments.filmStrength
        bloom = record.glow ?? preset.adjustments.bloom
        videoInput = record.videoInput
        trim = record.videoTrim ?? VideoTrim()
        crop = record.crop
        legacyShadows = record.shadowLift
    }

    public mutating func toggleGroup(_ effects: Set<EditEffect>) {
        if effects.isSubset(of: disabled) {
            disabled.subtract(effects)
        } else {
            disabled.formUnion(effects)
        }
    }

    /// Only the resolved copy goes to a renderer. A momentary comparison never
    /// changes the stored switches, preset, undo stack, or original media.
    public func effective(bypassing group: Set<EditEffect> = []) -> PhotoEdit {
        var result = self
        for effect in disabled.union(group) {
            switch effect {
            case .exposure:
                result.exposure = 0
                result.flashFillEV = 0
            case .blackPoint: result.grade.blackPoint = 0
            case .contrast: result.grade.contrast = 0
            case .pivot: result.grade.pivot = 0.5
            case .shadows:
                result.grade.shadows = 0
                result.legacyShadows = 0
            case .highlights: result.grade.highlights = 0
            case .variance: result.grade.variance = 0
            case .monochrome: result.grade.monochrome = false
            case .saturation: result.grade.saturation = 1
            case .crossover: result.crossover = 0
            case .grain: result.texture.grainOverride = 0
            case .grainSize: result.texture.grainSize = 1
            case .halation: result.texture.halationOn = false
            case .bloom: result.bloom = 0
            case .crop: result.crop = PhotoCrop()
            case .look: result.strength = 0
            case .trim: result.trim = VideoTrim()
            case .audio: break
            }
        }
        result.disabled = disabled.union(group).intersection([.audio])
        return result
    }

    /// Keep manual edits when changing the base, and follow preset defaults for untouched settings.
    public mutating func select(_ next: Preset, replacing old: Preset) {
        if grade == old.adjustments.editor { grade = next.adjustments.editor }
        if strength == old.adjustments.filmStrength { strength = next.adjustments.filmStrength }
        if bloom == old.adjustments.bloom { bloom = next.adjustments.bloom }
        crossover = next.adjustments.crossover
        presetID = next.id
    }

    public func applying(to preset: Preset) -> Preset {
        var result = preset
        var a = preset.adjustments
        a.editor = grade
        a.crossover = crossover
        a.filmStrength = strength
        a.bloom = bloom
        let resolved = texture.resolve(grain: preset.grain, halation: preset.halation, adjustments: &a)
        a.clamp()
        result.adjustments = a
        result.grain = resolved.grain
        result.halation = min(1, resolved.halation)
        result.isHidden = false
        return result
    }

    public func write(to record: inout CaptureRecord, using preset: Preset) {
        record.disabledEffects = disabled
        record.presetID = presetID
        record.evPushPull = exposure
        record.grainLevel = texture.nearestGrainLevel
        record.halationLevel = texture.nearestHalationLevel
        record.texture = texture
        record.crossover = preset.hasCrossover ? crossover : nil
        record.shadowLift = legacyShadows
        record.editorGrade = grade
        record.lutStrength = strength
        record.glow = bloom
        if record.kind == .video {
            record.videoTrim = trim
            record.videoInput = videoInput
        }
        record.crop = crop
    }
}

extension Preset {
    public var hasCrossover: Bool { id == ArriLook.presetID || adjustments.arriPair }
}
