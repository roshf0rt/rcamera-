/// Display-referred shoulder applied after the LUT. Moving all channels by the
/// same bounded offset preserves chroma and leaves the lower 35% untouched.
public enum HighlightCurve: Int, CaseIterable, Codable, Sendable {
    case deep = -3, soft, gentle, neutral, luminous, bright, brilliant

    public var label: String {
        switch self {
        case .deep: "Deep"
        case .soft: "Soft"
        case .gentle: "Gentle"
        case .neutral: "Original"
        case .luminous: "Luminous"
        case .bright: "Bright"
        case .brilliant: "Brilliant"
        }
    }

    public var strength: Double { Double(rawValue) * 0.3 }

    /// Keep in sync with applyHighlights in Grade.metal.
    public func apply(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        guard self != .neutral else { return rgb }
        let y = rgb.x * 0.299 + rgb.y * 0.587 + rgb.z * 0.114
        let t = min(max((y - 0.35) / 0.65, 0), 1)
        let offset = strength * 0.65 * t * t * (1 - t)
        return rgb + min(max(offset, -rgb.min()), 1 - rgb.max())
    }
}
