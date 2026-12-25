import Foundation

/// In and out points are fractions of the original clip, independent of frame rate.
public struct VideoTrim: Codable, Equatable, Sendable {
    public var start = 0.0
    public var end = 1.0

    public init() {}

    /// Snap along the source timeline, keeping enough material for playback on short clips.
    public mutating func move(start movingStart: Bool, to seconds: Double, duration: Double, fps: Double) {
        guard seconds.isFinite, duration.isFinite, duration > 0, fps.isFinite, fps > 0 else { return }
        let limit = min(duration, max(0.1, 2 / fps))
        let snapped = seconds >= duration ? duration : (seconds * fps).rounded() / fps
        if movingStart {
            start = max(0, min(end * duration - limit, snapped)) / duration
        } else {
            end = min(duration, max(start * duration + limit, snapped)) / duration
        }
    }

    public func bounds(seconds: Double, fps: Double) -> ClosedRange<Double> {
        guard seconds.isFinite, seconds > 0 else { return 0...0 }
        let minimum = min(seconds, max(0.1, 2 / max(1, fps)))
        let lower = min(seconds - minimum, max(0, start * seconds))
        return lower ... min(seconds, max(lower + minimum, end * seconds))
    }
}

/// Convert display-space pan to the camera's stored pixel coordinates before grading.
public struct VideoFraming: Equatable, Sendable {
    public let turns: Int
    public let rect: CropRect

    public init(width: Int, height: Int, sourceTurns: Int, crop: PhotoCrop) {
        turns = ((sourceTurns & 3) + (crop.clockwise & 3)) & 3
        var encoded = crop
        switch turns {
        case 1: encoded.x = crop.y; encoded.y = -crop.x
        case 2: encoded.x = -crop.x; encoded.y = -crop.y
        case 3: encoded.x = -crop.y; encoded.y = crop.x
        default: break
        }
        rect = encoded.rect(width: width, height: height)
    }
}

/// Keep drawing during a long slider drag. Only an unstarted request can be replaced.
@MainActor
public final class PreviewQueue {
    private var running: Task<Void, Never>?
    private var pending: (@MainActor () async -> Void)?

    public nonisolated init() {}

    public func submit(_ draw: @escaping @MainActor () async -> Void) {
        pending = draw
        guard running == nil else { return }
        running = Task {
            while !Task.isCancelled, let next = pending {
                pending = nil
                await next()
            }
            if !Task.isCancelled { running = nil }
        }
    }

    public func cancel() {
        pending = nil
        running?.cancel()
        running = nil
    }
}
