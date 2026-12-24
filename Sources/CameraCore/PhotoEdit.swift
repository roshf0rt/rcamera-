import Foundation

/// A stack of edits for one photo. Geometry and source exposure never travel with a preset.
public struct PhotoEdit: Equatable, Sendable {
    public var presetID = ""
    public var exposure = 0.0
    public var texture = PhotoTexture()
    public var crossover = 0.0
    public var grade = EditorGrade()
    public var strength = 1.0
    public var bloom = 0.0
    public var trim = VideoTrim()
    public var crop = PhotoCrop()
    public var legacyShadows = 0.0

    public init() {}

    public init(record: CaptureRecord, preset: Preset) {
        presetID = record.presetID
        exposure = record.evPushPull
        texture = record.resolvedTexture
        crossover = record.crossover ?? preset.adjustments.crossover
        grade = record.editorGrade ?? preset.adjustments.editor
        strength = record.lutStrength ?? preset.adjustments.filmStrength
        bloom = record.glow ?? preset.adjustments.bloom
        trim = record.videoTrim ?? VideoTrim()
        crop = record.crop
        legacyShadows = record.shadowLift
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
        if record.kind == .video { record.videoTrim = trim }
        record.crop = crop
    }
}

extension Preset {
    public var hasCrossover: Bool { id == ArriLook.presetID || adjustments.arriPair }
}
