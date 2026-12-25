import Foundation

/// A viewer drag has one owner until the finger lifts. The values are relative
/// to the current page so insertion of a capture does not change the selection.
public struct GallerySwipe: Equatable, Sendable {
    public enum Axis: Sendable { case horizontal, down, ignored }
    public enum Result: Equatable, Sendable { case stay, page(Int), dismiss }
    public private(set) var axis: Axis?
    public private(set) var x: CGFloat = 0
    public private(set) var y: CGFloat = 0

    public init() {}

    public mutating func update(translation: CGSize, width: CGFloat, index: Int, count: Int, blocked: Bool) {
        if blocked || width <= 0 || !(0..<count).contains(index) {
            axis = .ignored
            x = 0
            y = 0
            return
        }
        let dx = translation.width, dy = translation.height
        if axis == nil {
            if abs(dx) >= abs(dy) { axis = .horizontal }
            else { axis = dy > 0 ? .down : .ignored }
        }
        switch axis {
        case .horizontal:
            let outside = dx > 0 ? index == 0 : index == count - 1
            x = min(width, max(-width, dx)) * (outside ? 0.18 : 1)
        case .down: y = max(0, dy)
        default: break
        }
    }

    public func end(predicted: CGSize, width: CGFloat, index: Int, count: Int) -> Result {
        guard width > 0, (0..<count).contains(index) else { return .stay }
        switch axis {
        case .horizontal:
            let flick = abs(x) >= 12 && x * predicted.width > 0 && abs(predicted.width) >= width * 0.32
            guard abs(x) >= width * 0.22 || flick else { return .stay }
            let target = index + (x < 0 ? 1 : -1)
            return (0..<count).contains(target) ? .page(target) : .stay
        case .down:
            return y > 110 || (y > 0 && predicted.height > 420) ? .dismiss : .stay
        default: return .stay
        }
    }
}
