/// A mode key and then a shutter press can arrive before the session has finished switching.
/// Keep the latest mode and a single shutter press, and execute each only when it is safe.
public struct CaptureIntentQueue: Sendable {
    public enum Action: Equatable, Sendable {
        case switchMode(CaptureMode)
        case shutter
        case stopRecording
    }

    private var requestedMode: CaptureMode?
    private var pendingShutter = false

    public init() {}

    public mutating func requestMode(_ mode: CaptureMode) {
        if requestedMode != mode { pendingShutter = false }
        requestedMode = mode
    }

    public mutating func requestShutter() { pendingShutter = true }

    public mutating func clear() {
        requestedMode = nil
        pendingShutter = false
    }

    public mutating func next(mode: CaptureMode, phase: CameraPhase, capturing: Bool, shutterReady: Bool = true) -> Action? {
        guard !capturing else { return nil }
        if phase == .videoRecording, requestedMode == .photo { return .stopRecording }
        guard phase == .idle else { return nil }
        if let requestedMode, requestedMode != mode { return .switchMode(requestedMode) }
        requestedMode = nil
        if pendingShutter, shutterReady {
            pendingShutter = false
            return .shutter
        }
        return nil
    }
}
