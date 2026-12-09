/// Percent-level saturation in the camera's encoded image, before any preview look.
public struct RGBClipping: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let red = Self(rawValue: 1)
    public static let green = Self(rawValue: 2)
    public static let blue = Self(rawValue: 4)

    public struct Samples {
        private var counts = SIMD3<Int>(repeating: 0)
        private var total = 0

        public init() {}

        public mutating func add(_ rgb: SIMD3<Float>) {
            total += 1
            for channel in 0..<3 where rgb[channel] >= 0.99 { counts[channel] += 1 }
        }

        public var clipped: RGBClipping {
            guard total > 0 else { return [] }
            return [RGBClipping.red, .green, .blue].enumerated().reduce(into: RGBClipping()) { result, channel in
                if counts[channel.offset] * 100 >= total { result.insert(channel.element) }
            }
        }
    }

    public enum Matrix {
        case bt601, bt709, bt2020

        public func rgb(luma: Float, cb: Float, cr: Float) -> SIMD3<Float> {
            let (red, blue): (Float, Float) = switch self {
            case .bt601: (0.299, 0.114)
            case .bt709: (0.2126, 0.0722)
            case .bt2020: (0.2627, 0.0593)
            }
            let r = luma + 2 * (1 - red) * cr
            let b = luma + 2 * (1 - blue) * cb
            let g = (luma - red * r - blue * b) / (1 - red - blue)
            return SIMD3(r, g, b)
        }
    }
}
