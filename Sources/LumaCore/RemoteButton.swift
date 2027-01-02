/// System capture input carries no accessory identity. Treat a press and
/// a release as one shot. Do not send BLE commands from this input path.
public struct RemoteButton {
    public enum Phase { case down, up, cancel }
    private var held = false
    private var lastShot: Double?
    public init() {}

    public mutating func receive(_ phase: Phase, now: Double, enabled: Bool) -> Bool {
        guard enabled, now.isFinite else {held = false; return false}
        switch phase {
        case .cancel:
            held = false
            return false
        case .down:
            if held {return false}
            held = true
        case .up:
            let alreadyCaptured = held
            held = false
            if alreadyCaptured {return false}
        }
        if let lastShot, now-lastShot < 0.45 {return false}
        lastShot = now
        return true
    }
}
