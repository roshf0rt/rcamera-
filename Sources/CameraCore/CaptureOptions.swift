import Foundation

public enum FlashMode: String, CaseIterable, Codable, Sendable {
    case off
    case auto
    case on

    public var next: FlashMode {
        switch self {
        case .off: .auto
        case .auto: .on
        case .on: .off
        }
    }
}

public enum TimerOption: String, CaseIterable, Codable, Sendable {
    case off
    case threeSeconds
    case fiveSeconds
    case tenSeconds

    public var seconds: Int {
        switch self {
        case .off: 0
        case .threeSeconds: 3
        case .fiveSeconds: 5
        case .tenSeconds: 10
        }
    }

    public var next: TimerOption {
        let all = TimerOption.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

public struct CropRect: Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum AspectOption: String, CaseIterable, Codable, Sendable {
    case ratio4x3 = "4:3"
    case ratio3x2 = "3:2"
    case ratio16x9 = "16:9"
    case ratio1x1 = "1:1"

    public var label: String { rawValue }

    /// Long side over short side.
    public var longOverShort: Double {
        switch self {
        case .ratio4x3: 4.0 / 3.0
        case .ratio3x2: 3.0 / 2.0
        case .ratio16x9: 16.0 / 9.0
        case .ratio1x1: 1.0
        }
    }

    /// Height over width for a portrait frame.
    public var portraitHeightOverWidth: Double { longOverShort }

    public var next: AspectOption {
        let all = AspectOption.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    /// Largest centered rectangle with this aspect. Orientation follows the source.
    /// Width and height are rounded down to even numbers so video encoders accept them.
    public func cropRect(sourceWidth: Int, sourceHeight: Int) -> CropRect {
        let targetWidthOverHeight = sourceWidth >= sourceHeight ? longOverShort : 1.0 / longOverShort
        let sourceWidthOverHeight = Double(sourceWidth) / Double(sourceHeight)
        var width = sourceWidth
        var height = sourceHeight
        if sourceWidthOverHeight > targetWidthOverHeight {
            width = Int((Double(sourceHeight) * targetWidthOverHeight).rounded())
        } else {
            height = Int((Double(sourceWidth) / targetWidthOverHeight).rounded())
        }
        width = max(2, min(sourceWidth, width) & ~1)
        height = max(2, min(sourceHeight, height) & ~1)
        return CropRect(x: (sourceWidth - width) / 2, y: (sourceHeight - height) / 2, width: width, height: height)
    }
}

public enum EVScale {
    public static let range: ClosedRange<Double> = -2.0 ... 2.0
    public static let step = 0.1

    public static func snapped(_ value: Double) -> Double {
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        return (clamped / step).rounded() * step
    }

    /// Screen points a finger travels for one EV, on the ruler and on a swipe anywhere on the picture.
    public static let pointsPerEV = 180.0

    /// The exposure a swipe of `travel` points to the right of the picture reaches from `start`, not yet snapped.
    /// The ticks follow the finger, so the value under the centre mark falls as the finger goes right.
    public static func dragged(from start: Double, travel: Double) -> Double {
        min(max(start - travel / pointsPerEV, range.lowerBound), range.upperBound)
    }

    public static func format(_ value: Double) -> String {
        let snapped = snapped(value)
        let text = String(format: "%.1f", abs(snapped))
        if abs(snapped) < 0.05 { return "0.0" }
        return snapped > 0 ? "+" + text : "-" + text
    }
}

/// Meter readings from immediately before the flash pre-pulse. No image is retained.
public struct FlashMeter: Sendable {
    public let ev100: Double
    public let preview: Double?
    public let bias: Double

    public init?(aperture: Double, iso: Double, duration: Double, preview: Double?, bias: Double) {
        guard aperture > 0, iso > 0, duration > 0, bias.isFinite else { return nil }
        let ev = log2(100 * aperture * aperture / (iso * duration)) + bias
        guard ev.isFinite else { return nil }
        self.ev100 = ev
        self.bias = bias
        self.preview = preview
    }

    /// The curve uses a common RGB gain that approaches one at white.
    /// Solve its inverse at the measured brightness, with a small dead zone
    /// for differences between the live feed and the camera's HEIC tone map.
    public func fillEV(fired: Bool, captured: Double) -> Double {
        guard fired, ev100 > 7, captured.isFinite, captured > 0, captured < 0.55 else { return 0 }
        let ambient = preview ?? (0.36 * exp2(min(0, bias) / 2.2))
        guard ambient.isFinite, ambient > 0, ambient <= 1 else { return 0 }
        let target = min(0.55, ambient * 0.94)
        guard captured < target else { return 0 }
        let gain = target * (1 - captured) / (captured * (1 - target))
        let daylight = min(1, (ev100 - 7) / 3)
        return min(1.8, 2.2 * log2(gain)) * daylight
    }

    public static func gain(forEV ev: Double) -> Double {
        guard ev.isFinite else { return 1 }
        return exp2(min(1.8, max(0, ev)) / 2.2)
    }
}
