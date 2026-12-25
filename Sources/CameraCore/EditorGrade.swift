import Foundation

/// Display-referred corrections after the preset. The Metal LUT builder mirrors this reference.
public struct EditorGrade: Equatable, Codable, Sendable {
    public var contrast = 0.0
    public var pivot = 0.5
    public var shadows = 0.0
    public var highlights = 0.0
    public var blackPoint = 0.0
    public var variance = 0.0
    public var saturation = 1.0
    public var monochrome = false

    public init() {}

    public var isNeutral: Bool {
        contrast == 0 && shadows == 0 && highlights == 0 && blackPoint == 0 &&
            variance == 0 && saturation == 1 && !monochrome
    }

    public mutating func clamp() {
        contrast = LookAdjustments.clamp(contrast, -1, 1)
        pivot = LookAdjustments.clamp(pivot, 0.05, 0.95)
        shadows = LookAdjustments.clamp(shadows, -1, 1)
        highlights = LookAdjustments.clamp(highlights, -1, 1)
        blackPoint = LookAdjustments.clamp(blackPoint, -1, 1)
        variance = LookAdjustments.clamp(variance, -1, 1)
        saturation = LookAdjustments.clamp(saturation, 0, 2)
    }

    /// One rational segment on each side, with the same slope at the pivot.
    public func lightness(_ l: Double) -> Double {
        let p = min(0.95, max(0.05, pivot))
        let span = l < p ? p : 1 - p
        let slope = exp2(1.7 * contrast)
        let x = p + (l - p) * slope / (1 + (slope - 1) * abs(l - p) / span)
        let zones = 0.9 * x * (1 - x) * (shadows * (1 - x) + highlights * x)
        let y = x + zones
        return ToneMath.clamp01(y - 0.12 * blackPoint * (1 - y) * (1 - y))
    }

    private static func smooth(_ lo: Double, _ hi: Double, _ x: Double) -> Double {
        let t = ToneMath.clamp01((x - lo) / (hi - lo))
        return t * t * (3 - 2 * t)
    }

    /// Six smooth hue families. Protect near neutrals and attenuate changes around orange.
    func adjust(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        let l = lightness(lab.x)
        if monochrome || saturation == 0 { return SIMD3(l, 0, 0) }
        let c = hypot(lab.y, lab.z)
        guard variance != 0, c > 0.002 else { return SIMD3(l, lab.y * saturation, lab.z * saturation) }
        let h = atan2(lab.z, lab.y)
        // Fade skin protection for vivid reds and oranges. Vary the sector
        // origin with chroma so a whole hue does not stay fixed at every intensity.
        let vivid = Self.smooth(0.10, 0.18, c)
        let skin = (1 - vivid) * Self.smooth(0.966, 0.997, cos(h - 0.70))
        let protection = Self.smooth(0.002, 0.017, c) * (1 - 0.95 * skin)
        // In each 60° sector scale tan(phase / 2) by (1 + k) / (1 - k).
        // Unlike increasing the old sine amplitude, this keeps hues in order and
        // joins adjacent sectors smoothly. The atan2 form is finite at ±pi.
        let amount = min(1, max(-1, variance))
        let k = 0.84 * amount * (1.55 - 0.55 * abs(amount)) * protection
        let phase = 6 * (h - 0.436332313 + 0.13962634 * vivid)
        let angle = h + atan2(k * sin(phase), 1 - k * cos(phase)) / 3
        return SIMD3(l, c * saturation * cos(angle), c * saturation * sin(angle))
    }

    static func lab(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        func linear(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        let r = linear(rgb.x), g = linear(rgb.y), b = linear(rgb.z)
        let l = cbrt(0.4122214708*r + 0.5363325363*g + 0.0514459929*b)
        let m = cbrt(0.2119034982*r + 0.6806995451*g + 0.1073969566*b)
        let s = cbrt(0.0883024619*r + 0.2817188376*g + 0.6299787005*b)
        return SIMD3(0.2104542553*l + 0.793617785*m - 0.0040720468*s,
                     1.9779984951*l - 2.428592205*m + 0.4505937099*s,
                     0.0259040371*l + 0.7827717662*m - 0.808675766*s)
    }

    private static func linearRGB(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        func cube(_ x: Double) -> Double { x * x * x }
        let l = cube(lab.x + 0.3963377774*lab.y + 0.2158037573*lab.z)
        let m = cube(lab.x - 0.1055613458*lab.y - 0.0638541728*lab.z)
        let s = cube(lab.x - 0.0894841775*lab.y - 1.291485548*lab.z)
        return SIMD3(4.0767416621*l - 3.3077115913*m + 0.2309699292*s,
                     -1.2684380046*l + 2.6097574011*m - 0.3413193965*s,
                     -0.0041960863*l - 0.7034186147*m + 1.707614701*s)
    }

    public func apply(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        guard !isNeutral else { return rgb }
        let lab = adjust(Self.lab(rgb))
        var out = Self.linearRGB(lab)
        // Reduce chroma only outside the display gamut, along the same hue at fixed L.
        if out.min() < -0.000001 || out.max() > 1.000001 {
            var low = 0.0, high = 1.0
            for _ in 0 ..< 8 {
                let t = (low + high) / 2
                let candidate = Self.linearRGB(SIMD3(lab.x, lab.y*t, lab.z*t))
                if candidate.min() >= 0 && candidate.max() <= 1 { low = t } else { high = t }
            }
            out = Self.linearRGB(SIMD3(lab.x, lab.y*low, lab.z*low))
        }
        func gamma(_ x: Double) -> Double {
            ToneMath.clamp01(x <= 0.0031308 ? 12.92*x : 1.055*pow(x, 1/2.4) - 0.055)
        }
        return SIMD3(gamma(out.x), gamma(out.y), gamma(out.z))
    }
}

/// Geometry belongs to a photo, never to its preset. Nil aspect restores the original framing.
public struct PhotoCrop: Codable, Equatable, Sendable {
    public var aspect: AspectOption?
    public var clockwise = 0
    public var scale = 1.0
    public var x = 0.0
    public var y = 0.0

    public init() {}

    public func rect(width: Int, height: Int) -> CropRect {
        let bounds = aspect?.cropRect(sourceWidth: width, sourceHeight: height)
            ?? CropRect(x: 0, y: 0, width: width, height: height)
        let factor = LookAdjustments.clamp(scale, 1, 4)
        let w = min(width, max(2, Int(Double(bounds.width) / factor) & ~1))
        let h = min(height, max(2, Int(Double(bounds.height) / factor) & ~1))
        func origin(_ available: Int, _ offset: Double) -> Int {
            Int((Double(available) * (1 + LookAdjustments.clamp(offset, -1, 1)) / 2).rounded())
        }
        return CropRect(x: origin(width - w, x), y: origin(height - h, y), width: w, height: h)
    }
}

/// One undo step per gesture, even when it sends many slider updates.
public struct EditHistory<Value: Equatable> {
    private var past = [Value]()
    private var future = [Value]()
    public init() {}
    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }
    public mutating func record(from old: Value, to new: Value) {
        guard old != new else { return }
        past.append(old)
        if past.count > 80 { past.removeFirst() }
        future.removeAll()
    }
    public mutating func undo(_ current: Value) -> Value {
        guard let value = past.popLast() else { return current }
        future.append(current)
        return value
    }
    public mutating func redo(_ current: Value) -> Value {
        guard let value = future.popLast() else { return current }
        past.append(current)
        return value
    }
}
