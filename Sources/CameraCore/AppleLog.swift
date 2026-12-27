import Foundation

/// Apple Log, as published in Apple's "Apple Log Profile" white paper, and a neutral conversion to Rec.709.
///
/// The camera can stay in Apple Log for every preset: a preset with its own Apple Log LUT uses it, any other
/// preset gets `neutralRec709LUT()` followed by its normal LUT. Lampa ships the same idea as
/// `neutral_appleLog`; this one is computed from the published curve.
public enum AppleLog {
    static let r0: Float = -0.05641088
    static let rt: Float = 0.01
    static let c: Float = 47.28711236
    static let beta: Float = 0.00964052
    static let gamma: Float = 0.08550479
    static let delta: Float = 0.69336945
    /// Encoded value at `rt`, where the curve changes from the parabola to the log segment.
    static let pt: Float = c * (rt - r0) * (rt - r0)

    /// Scene-linear reflectance to Apple Log.
    public static func encode(_ r: Float) -> Float {
        if r >= rt { return gamma * log2(r + beta) + delta }
        if r >= r0 { return c * (r - r0) * (r - r0) }
        return 0
    }

    /// Apple Log to scene-linear reflectance.
    public static func decode(_ p: Float) -> Float {
        if p >= pt { return pow(2, (p - delta) / gamma) - beta }
        if p > 0 { return (p / c).squareRoot() + r0 }
        return r0
    }

    /// Linear Rec.2020 to linear Rec.709 primaries.
    static let rec2020To709: [[Float]] = [
        [1.6605, -0.5876, -0.0728],
        [-0.1246, 1.1329, -0.0083],
        [-0.0182, -0.1006, 1.1187],
    ]

    /// Linear up to 0.6, then a smooth shoulder towards 1, so highlights roll off instead of clipping.
    static func toneMap(_ x: Float) -> Float {
        let knee: Float = 0.6
        guard x > knee else { return max(x, 0) }
        return knee + (1 - knee) * (1 - exp(-(x - knee) / (1 - knee)))
    }

    /// Rec.709 OETF.
    static func rec709(_ l: Float) -> Float {
        l < 0.018 ? 4.5 * l : 1.099 * pow(l, 0.45) - 0.099
    }

    /// Apple Log R'G'B' (Rec.2020) to display Rec.709, neutral: 18% grey lands at about 0.41.
    public static func toRec709(r: Float, g: Float, b: Float) -> (Float, Float, Float) {
        let linear = [decode(r), decode(g), decode(b)]
        let m = rec2020To709
        let out = (0 ..< 3).map { row in
            let value = m[row][0] * linear[0] + m[row][1] * linear[1] + m[row][2] * linear[2]
            return min(max(rec709(toneMap(value)), 0), 1)
        }
        return (out[0], out[1], out[2])
    }

    // MARK: Apple Log 2

    /// Linear Apple Wide Gamut (Apple Log 2's primaries) to linear Rec.2020 (Apple Log's), D65 on both sides.
    /// From the primaries in Apple's "Apple Log 2 Profile": R 0.725/0.301, G 0.221/0.814, B 0.068/−0.076.
    /// Through ACES the same primaries give OCIO's published Apple Log 2 matrix, which checks them.
    static let appleWideGamutTo2020: [[Float]] = [
        [1.0281009, 0.0989788, -0.1270798],
        [0.0025203, 1.1708496, -0.1733700],
        [-0.0220876, -0.0640504, 1.0861380],
    ]

    /// An Apple Log 2 pixel as the Apple Log pixel of the same light. Apple Log 2 keeps the Apple Log curve and
    /// only widens the primaries, so this decodes, changes primaries and encodes again. Colours outside Rec.2020
    /// are clipped to its edge.
    public static func log2ToLog1(r: Float, g: Float, b: Float) -> (Float, Float, Float) {
        let linear = [decode(r), decode(g), decode(b)]
        let m = appleWideGamutTo2020
        let out = (0 ..< 3).map { row in
            min(max(encode(m[row][0] * linear[0] + m[row][1] * linear[1] + m[row][2] * linear[2]), 0), 1)
        }
        return (out[0], out[1], out[2])
    }

    public static func log2ToLog1LUT(size: Int = 33) -> LUT3D {
        var values: [Float] = []
        values.reserveCapacity(size * size * size * 4)
        let scale = Float(size - 1)
        for b in 0 ..< size {
            for g in 0 ..< size {
                for r in 0 ..< size {
                    let out = log2ToLog1(r: Float(r) / scale, g: Float(g) / scale, b: Float(b) / scale)
                    values += [out.0, out.1, out.2, 1]
                }
            }
        }
        return try! LUT3D(size: size, rgba: values)
    }

    /// An Apple Log LUT made to take Apple Log 2: the conversion first, then `lut`, baked at `lut`'s size.
    /// Every Apple Log LUT, and the neutral chain of presets without one, works in Apple Log 2 this way.
    public static func forLog2(_ lut: LUT3D) -> LUT3D {
        log2ToLog1LUT(size: max(lut.size, 33)).followed(by: lut)
    }

    /// Linear Rec.2020 to linear Apple Wide Gamut: the inverse of `appleWideGamutTo2020`. Rec.2020 sits inside
    /// Apple Wide Gamut, so nothing is clipped this way.
    static let rec2020ToAppleWideGamut: [[Float]] = [
        [0.9750429, -0.0768565, 0.1018136],
        [0.0008446, 0.8615375, 0.1376180],
        [0.0198782, 0.0492426, 0.9308792],
    ]

    /// An Apple Log pixel as the Apple Log 2 pixel of the same light.
    public static func log1ToLog2(r: Float, g: Float, b: Float) -> (Float, Float, Float) {
        let linear = [decode(r), decode(g), decode(b)]
        let m = rec2020ToAppleWideGamut
        let out = (0 ..< 3).map { row in
            min(max(encode(m[row][0] * linear[0] + m[row][1] * linear[1] + m[row][2] * linear[2]), 0), 1)
        }
        return (out[0], out[1], out[2])
    }

    public static func log1ToLog2LUT(size: Int = 33) -> LUT3D {
        var values: [Float] = []
        values.reserveCapacity(size * size * size * 4)
        let scale = Float(size - 1)
        for b in 0 ..< size {
            for g in 0 ..< size {
                for r in 0 ..< size {
                    let out = log1ToLog2(r: Float(r) / scale, g: Float(g) / scale, b: Float(b) / scale)
                    values += [out.0, out.1, out.2, 1]
                }
            }
        }
        return try! LUT3D(size: size, rgba: values)
    }

    /// An Apple Log 2 LUT made to take Apple Log: the conversion first, then `lut`, baked at `lut`'s size.
    public static func forLog1(_ lut: LUT3D) -> LUT3D {
        log1ToLog2LUT(size: max(lut.size, 33)).followed(by: lut)
    }

    public static func neutralRec709LUT(size: Int = 33) -> LUT3D {
        var values: [Float] = []
        values.reserveCapacity(size * size * size * 4)
        let scale = Float(size - 1)
        for b in 0 ..< size {
            for g in 0 ..< size {
                for r in 0 ..< size {
                    let out = toRec709(r: Float(r) / scale, g: Float(g) / scale, b: Float(b) / scale)
                    values += [out.0, out.1, out.2, 1]
                }
            }
        }
        // The size is in range and the count matches, so this cannot fail.
        return try! LUT3D(size: size, rgba: values)
    }

    /// Adapt a Log-only look to an SDR source: undo the Rec.709 transfer curve, change primaries from
    /// Rec.709 to Rec.2020, then encode Apple Log. This cannot recover highlights already lost in SDR.
    /// Baked when packaging the catalogue, never while switching modes or looks on the camera.
    public static func forRec709(_ logLUT: LUT3D) -> LUT3D {
        let size = max(logLUT.size, 33)
        let scale = Float(size - 1)
        func linear(_ value: Float) -> Float {
            value < 0.081 ? value / 4.5 : pow((value + 0.099) / 1.099, 1 / 0.45)
        }
        var values: [Float] = []
        values.reserveCapacity(size * size * size * 4)
        for b in 0 ..< size {
            for g in 0 ..< size {
                for r in 0 ..< size {
                    let red = linear(Float(r) / scale), green = linear(Float(g) / scale), blue = linear(Float(b) / scale)
                    let out = logLUT.apply(
                        r: encode(0.627404 * red + 0.329283 * green + 0.043313 * blue),
                        g: encode(0.069097 * red + 0.919540 * green + 0.011362 * blue),
                        b: encode(0.016391 * red + 0.088013 * green + 0.895595 * blue)
                    )
                    values += [out.r, out.g, out.b, 1]
                }
            }
        }
        return try! LUT3D(size: size, rgba: values)
    }
}

extension LUT3D {
    /// This LUT followed by `next`, baked into one LUT of this LUT's size.
    public func followed(by next: LUT3D) -> LUT3D {
        var values = rgba
        for index in stride(from: 0, to: values.count, by: 4) {
            let out = next.apply(r: values[index], g: values[index + 1], b: values[index + 2])
            values[index] = out.r
            values[index + 1] = out.g
            values[index + 2] = out.b
        }
        return try! LUT3D(size: size, rgba: values)
    }
}

/// Source controls shared by Apple Log and Apple Log 2. Zone masks are
/// evaluated on the encoded source. Gain is in scene-linear stops.
public struct LogLight: Equatable, Sendable {
    public let ev: Float
    public let shadows: Float
    public let highlights: Float

    public init(edit: PhotoEdit) {
        ev = Float(edit.exposure)
        shadows = Float(edit.grade.shadows)
        highlights = Float(edit.grade.highlights)
    }

    /// The rest of the grade stays display-referred. Don't apply the zones twice.
    public static func split(edit: PhotoEdit, log: Bool, adjustments: inout LookAdjustments) -> LogLight? {
        guard log else {
            adjustments.postExposure += edit.exposure
            return nil
        }
        adjustments.editor.shadows = 0
        adjustments.editor.highlights = 0
        return LogLight(edit: edit)
    }

    // CPU reference for the Metal pass on a neutral ramp.
    public func apply(_ value: Float) -> Float {
        func smooth(_ lo: Float, _ hi: Float) -> Float {
            let t = min(1, max(0, (value - lo) / (hi - lo)))
            return t * t * (3 - 2 * t)
        }
        let stops = ev + shadows * (1 - smooth(0.20, 0.49)) + highlights * smooth(0.49, 0.82)
        if stops == 0 { return value }
        return min(1, AppleLog.encode(AppleLog.decode(value) * exp2(stops)))
    }
}
