import Foundation

public enum VideoBitrate: Int, CaseIterable, Codable, Sendable {
    case automatic = 0
    case mbps20 = 20
    case mbps40 = 40
    case mbps60 = 60
    case mbps100 = 100
    case mbps150 = 150

    public var label: String { self == .automatic ? "Auto" : "\(rawValue) Mbps" }

    /// Based on the frames actually sent to the encoder, including any device-format fallback.
    public func bitsPerSecond(width: Int, height: Int, fps: Int) -> Int {
        if self != .automatic { return rawValue * 1_000_000 }
        let rate = fps > 60 ? 0.06 : 0.12
        return max(6_000_000, Int(Double(width) * Double(height) * Double(fps) * rate))
    }
}

public enum PhotoCaptureQuality: String, CaseIterable, Codable, Sendable {
    case speed, balanced, quality

    public var label: String {
        switch self {
        case .speed: "Fast"
        case .balanced: "Balanced"
        case .quality: "Maximum detail"
        }
    }
}
