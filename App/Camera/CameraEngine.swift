import AVFoundation
import os
import QuartzCore
import CameraCore
import Observation
import UIKit

/// Drives the camera. Every change to the session goes through `CameraStateMachine`; the effects it
/// returns are what actually touch `CaptureSessionController`.
@MainActor
@Observable
final class CameraEngine {
    enum Access {
        case unknown, granted, denied
    }

    /// The preset resolved for each kind of input. `appleLog` is the preset's Apple Log LUT, or a neutral
    /// Apple Log → Rec.709 conversion followed by its video LUT, so every preset works in Apple Log.
    struct Looks {
        var photo = FilmLook.identity
        var video = FilmLook.identity
        var appleLog: FilmLook?
        /// The same look for Apple Log 2 frames: an exact Log 2 → Log conversion, then `appleLog`.
        var appleLog2: FilmLook?
    }

    struct PhotoResult {
        var raw: Data?
        var processed: Data?
        var aspect: AspectOption
        var mirror: Bool
        var date: Date
        /// How the phone was held when the shutter was pressed.
        var orientation: DeviceOrientation = .portrait
        var deferredProxy: Data?
        var rawFormat: RAWFormat?
    }

    /// How the phone is held now; photos and videos are turned to match, and the waveform runs across.
    var deviceOrientation: DeviceOrientation = .portrait {
        didSet { if deviceOrientation != oldValue { updateAssist() } }
    }

    private(set) var machine: CameraStateMachine
    private(set) var access: Access = .unknown
    private(set) var zoomStops: [ZoomStop] = []
    /// Which chip the zoom sits on, and the live value it shows between stops.
    private(set) var zoomReading = ZoomStop.Reading(stop: nil, live: nil)
    private(set) var zoomFactor = 1.0
    private(set) var isAELocked = false
    private(set) var evBias = 0.0
    private(set) var countdown: Int?
    private(set) var recordingSeconds = 0.0
    private(set) var isCapturing = false
    private(set) var rawAvailable = false
    /// Frame rates the camera runs, by video width.
    private(set) var frameRates: [Int: [Int]] = [:]
    /// Shutter, ISO and, with AutoMotion on, its status, in video mode.
    private(set) var cineState: CaptureSessionController.CineState?
    /// The luma waveform of the viewfinder while it is on.
    private(set) var waveform: CGImage?
    /// The viewfinder's histogram while it is on.
    private(set) var histogram: Histogram?
    private(set) var appleLogActive = false
    /// The Log that runs is Apple Log 2 (`AppSettings.appleLog2` on a camera that has it).
    private(set) var appleLog2Active = false
    /// Shown over the viewfinder while the session rebuilds, until fresh frames arrive (Lampa's "unblur").
    private(set) var showsSwitchBlur = false
    var message: String?
    /// A short note shown over the viewfinder for a moment, not an alert: why a tap did nothing.
    private(set) var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    var phase: CameraPhase { machine.phase }
    var mode: CaptureMode { machine.configuration.mode }
    var lens: LensID { machine.configuration.lens }
    /// True while the session is switching between photo and video.
    var isSwitchingMode: Bool { phase == .reconfiguringMode }
    var isRecording: Bool { [.startingRecording, .videoRecording, .finishingRecording, .reconfiguringLensInRecording].contains(phase) }

    @ObservationIgnored let controller = CaptureSessionController()
    @ObservationIgnored var onPhoto: ((PhotoResult) -> Void)?
    /// The finished video, whether it was recorded as flat Apple Log, and whether that Log is Apple Log 2.
    @ObservationIgnored var onVideo: ((URL, Bool, Bool) -> Void)?
    @ObservationIgnored private var recordingKeepsLog = false
    @ObservationIgnored private var recordingIsLog2 = false
    @ObservationIgnored var onModeChanged: ((CaptureMode) -> Void)?
    /// The video format had to step down to fit the camera's hardware budget.
    @ObservationIgnored var onFormatFallback: ((VideoFormat) -> Void)?

    @ObservationIgnored private var settings: AppSettings
    @ObservationIgnored private var looks = Looks()
    /// One back camera runs (Bayer RAW, video with AutoMotion, or the Separate cameras setting): lenses change by swapping cameras, so a pinch hands over itself.
    @ObservationIgnored private var isSingleCamera = false
    @ObservationIgnored private var appleLogRequested = false
    /// The last note about Apple Log missing from a frame rate, so it is shown once and not on every change.
    @ObservationIgnored private var lastLogNote: String?
    @ObservationIgnored private var focalLengths = ZoomStop.defaultFocalLengths
    @ObservationIgnored private var digitalZoom = 1.0
    @ObservationIgnored private var recordingTimer: Timer?
    @ObservationIgnored private var recordingStart: Date?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    /// How far the frames of the camera in use are turned (90 almost everywhere), and what was measured per camera.
    @ObservationIgnored private var rotationAngle: CGFloat = 90
    @ObservationIgnored private var portraitAngles: [String: CGFloat] = [:]

    private(set) var availablePhotoResolutions: [PhotoResolution] = [.mp12]
    private(set) var supportsManualFocus = false
    @ObservationIgnored private var maximumDigitalZoom = 30.0
    @ObservationIgnored private var nativeZoomRange: ClosedRange<Double> = 1 ... 30
    var zoomRange: ClosedRange<Double> {
        #if RWATER
        if !isSingleCamera || lens == .front { return nativeZoomRange }
        #endif
        let factor = zoomValue(ZoomStop(lens: lens, label: ""))
        let low = isRecording || lens == .front ? factor : (zoomStops.map { zoomValue($0) }.min() ?? 1)
        let high = isRecording || focalLengths.count <= 1 ? min(Self.maxZoom, factor * maximumDigitalZoom) : Self.maxZoom
        return low ... max(low, high)
    }

    private(set) var isPreparing = false
    private(set) var isConfiguring = false
    private(set) var activeVideoFormat = VideoFormat.hd1080p30
    #if RWATER
    private static let performance = OSSignposter(subsystem: "com.rcamera.rwater", category: "Camera")
    private(set) var openGateFrameRates: [Int] = []
    private(set) var openGateLogFrameRates: [Int] = []
    private(set) var activePhotoResolution: PhotoResolution = .mp12
    private(set) var usesNativePreview = true
    private(set) var logOpenGateReady = false
    private(set) var photoReady = false
    private(set) var whiteBalanceHeld = false
    @ObservationIgnored private var whiteBalanceChangePending = false
    private(set) var rgbClipping: RGBClipping = []
    private let logOpenGateRecoveryURL: URL?
    @ObservationIgnored private var logOpenGateAttempt: UUID?
    @ObservationIgnored private var openGateLenses: Set<LensID> = []

    var viewfinderLayer: CALayer { usesNativePreview ? controller.nativePreviewLayer : displayLayer }

    var recordingBlockReason: String? {
        guard mode == .video, settings.videoOpenGate, !isConfiguring, !isPreparing else { return nil }
        if settings.appleLogVideo, !logOpenGateReady {
            if activeVideoFormat.openGate && appleLogActive {
                return "Камера не подтвердила 10-битный кадр Open Gate. Переключите формат и попробуйте снова."
            }
            return lens == .front ? "Log Open Gate доступен на задней камере при поддержке формата."
                : "Этот объектив не даёт 10-битный Log Open Gate. Смените формат в настройках."
        }
        if !activeVideoFormat.openGate { return "На этой камере Open Gate недоступен." }
        return nil
    }
    @ObservationIgnored private var recordingWatchdog: Task<Void, Never>?
    @ObservationIgnored private var captureIntents = CaptureIntentQueue()
    @ObservationIgnored private var reconfigurationTask: Task<Void, Never>?
    @ObservationIgnored private var configurationPending = false
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var startRequested = false
    @ObservationIgnored private var lifecycleGeneration = 0
    private enum ZoomIntent { case stop(ZoomStop), continuous(Double) }
    @ObservationIgnored private var pendingZoomIntent: ZoomIntent?
    var isReady: Bool { isRunning && !isPreparing }
    #endif

    var displayLayer: AVSampleBufferDisplayLayer { controller.hub.displayLayer }

    init(settings: AppSettings, logOpenGateRecoveryURL: URL? = nil) {
        self.settings = settings
        #if RWATER
        self.logOpenGateRecoveryURL = logOpenGateRecoveryURL
        #endif
        machine = CameraStateMachine(configuration: CameraConfiguration(
            mode: settings.lastCaptureMode,
            format: settings.videoFormat,
            lens: .wide
        ))
    }

    // MARK: Lifecycle

    func start() async {
        #if RWATER
        startRequested = true
        guard !isPreparing, !isRunning else { return }
        let startup = Self.performance.beginInterval("Camera startup")
        defer { Self.performance.endInterval("Camera startup", startup) }
        isPreparing = true
        lifecycleGeneration += 1
        let generation = lifecycleGeneration
        defer {
            isPreparing = false
            if startRequested, !isRunning, generation != lifecycleGeneration {
                Task { await self.start() }
            } else { drainZoomIntent(); drainCaptureIntents() }
        }
        #endif
        guard await controller.requestVideoAccess() else {
            access = .denied
            return
        }
        access = .granted
        #if RWATER
        guard generation == lifecycleGeneration else { return }
        controller.observePhotoReadiness { [weak self] ready in
            Task { @MainActor in
                guard let self else { return }
                self.photoReady = ready
                if ready { self.drainCaptureIntents() }
            }
        }
        #else
        if mode == .video { _ = await controller.requestMicrophoneAccess() }
        #endif
        let info = await applyConfig()
        #if RWATER
        guard generation == lifecycleGeneration else { controller.stop(); return }
        guard info.deviceID != nil else {
            message = "The camera could not be started. Close and reopen RWater."
            return
        }
        isRunning = true
        send(.reconfigurationSessionDidFinish)
        Task {
            guard await controller.requestMicrophoneAccess(), generation == lifecycleGeneration, isRunning else { return }
            controller.prepareMicrophone()
        }
        #endif
    }

    func stop() {
        #if RWATER
        lifecycleGeneration += 1
        startRequested = false
        photoReady = false
        rgbClipping = []
        isRunning = false
        captureIntents.clear()
        pendingZoomIntent = nil
        configurationPending = false
        reconfigurationTask?.cancel()
        recordingWatchdog?.cancel()
        if phase == .videoRecording {
            send(.stopRecordingTap)
        } else if phase == .startingRecording {
            controller.stopRecording { [weak self] _, _ in
                Task { @MainActor in self?.send(.videoRecordingDidFinish) }
            }
        }
        #endif
        countdownTask?.cancel()
        controller.stop()
    }

    func setLooks(_ looks: Looks) {
        self.looks = looks
        updateHub()
        #if !RWATER
        reapplyIfAppleLogChanged()
        #endif
    }

    func update(settings new: AppSettings) {
        let old = settings
        settings = new
        #if RWATER
        if new.underwaterClipping != old.underwaterClipping { syncClippingMeter() }
        if new.lastCaptureMode != old.lastCaptureMode {
            var previous = old
            previous.lastCaptureMode = new.lastCaptureMode
            if previous == new { return }
        }
        #endif
        if new.videoFormat != old.videoFormat, !isRecording {
            send(.updateVideoConfiguration(new.videoFormat))
        } else if new.autoMotion != old.autoMotion, mode == .video, lens != .front, !isRecording {
            // AutoMotion needs one camera; the combined one returns when it is off.
            refreshConfiguration()
        } else if (new.videoStabilization != old.videoStabilization || new.capturesRAW != old.capturesRAW || new.rawFormat != old.rawFormat || new.photoResolution != old.photoResolution || new.separateCameras != old.separateCameras || new.autoMacro != old.autoMacro || new.appleLog2 != old.appleLog2), !isRecording {
            refreshConfiguration()
        } else {
            reapplyIfAppleLogChanged()
        }
        if new.digitalZoomStop != old.digitalZoomStop {
            refreshStops()
            if let active = zoomReading.stop, !zoomStops.contains(active), let fallback = zoomStops.first(where: { $0.lens == lens }) {
                selectZoom(fallback)
            }
        }
        updateHub()
        syncExposure()
    }

    #if RWATER
    private func syncClippingMeter() {
        guard settings.underwaterClipping else {
            controller.hub.setClippingHandler(nil)
            rgbClipping = []
            return
        }
        controller.hub.setClippingHandler { [weak self] channels in
            Task { @MainActor in
                guard let self, self.settings.underwaterClipping, self.isRunning,
                      self.rgbClipping != channels else { return }
                self.rgbClipping = channels
            }
        }
    }

    func toggleWhiteBalanceHold() {
        guard mode == .video, isRunning, !isConfiguring, !isPreparing, !whiteBalanceChangePending else { return }
        whiteBalanceChangePending = true
        let generation = lifecycleGeneration
        let currentLens = lens
        controller.toggleWhiteBalanceHold { [weak self] held in
            Task { @MainActor in
                guard let self else { return }
                self.whiteBalanceChangePending = false
                guard self.mode == .video, self.lifecycleGeneration == generation, self.lens == currentLens else { return }
                if let held {
                    self.whiteBalanceHeld = held
                } else {
                    self.showNotice("Фиксация баланса белого недоступна на этой камере.")
                }
            }
        }
    }
    #endif

    /// Video mode reads shutter and ISO out, and AutoMotion runs there when it is on. White balance and the
    /// viewfinder aids apply in both modes.
    private func syncExposure() {
        if controller.onCineState == nil {
            controller.onCineState = { [weak self] state in
                Task { @MainActor in self?.cineState = state }
            }
            controller.hub.setScopesHandler { [weak self] image, histogram in
                Task { @MainActor in
                    guard let self else { return }
                    if self.settings.waveform, let image { self.waveform = image }
                    if self.settings.histogram, let histogram { self.histogram = histogram }
                }
            }
        }
        #if RWATER
        // Native AE only: no shutter/ISO loop, ETTR, histogram or exposure timer in RWater.
        controller.setExposureMonitor(video: false, autoMotion: false, fps: settings.videoFPS)
        #else
        controller.setExposureMonitor(
            video: mode == .video,
            autoMotion: settings.autoMotion,
            fps: settings.videoFPS,
            holdsShutter: true,
            ettr: mode == .video && appleLogActive ? settings.logETTR : 0
        )
        #endif
        controller.setWhiteBalance(kelvin: settings.whiteBalanceKelvin, tint: settings.whiteBalanceTint)
        updateAssist()
        if !settings.waveform { waveform = nil }
        if !settings.histogram { histogram = nil }
    }

    private func updateAssist() {
        controller.hub.setAssist(
            zebra: settings.zebra,
            falseColor: settings.falseColor,
            peaking: settings.focusPeaking,
            histogram: settings.histogram,
            waveform: settings.waveform,
            quarterTurns: deviceOrientation.quarterTurns
        )
    }

    // MARK: User actions

    func selectMode(_ new: CaptureMode) {
        #if RWATER
        captureIntents.requestMode(new)
        drainCaptureIntents()
        #else
        changeMode(new)
        #endif
    }

    private func changeMode(_ new: CaptureMode) {
        guard new != mode else { return }
        let previousZoom = digitalZoom
        #if !RWATER
        digitalZoom = 1
        #endif
        if send(.switchMode(new)) {
            #if RWATER
            showsSwitchBlur = true
            #endif
            // Crop and look follow at once; when photo and video share a format this is the whole switch.
            refreshStops()
            updateHub()
            onModeChanged?(new)
        } else {
            digitalZoom = previousZoom
        }
    }

    /// A button of an underwater housing (`HousingRemote`). Zoom presses step; `factor` is the step, smaller
    /// while a key is held.
    func housingAction(_ action: HousingRemote.Action, factor: Double = HousingRemote.stepFactor) {
        switch action {
        case .zoomIn, .zoomOut:
            guard lens != .front else { return }
            #if RWATER
            let current: Double
            switch pendingZoomIntent {
            case .continuous(let target): current = target
            case .stop(let stop): current = zoomValue(stop)
            case nil: current = absoluteZoom
            }
            setContinuousZoom(HousingRemote.zoom(current, action, factor: factor, range: zoomRange))
            #else
            let lowest = zoomStops.map { zoomValue($0) }.min() ?? 1
            setContinuousZoom(HousingRemote.zoom(absoluteZoom, action, factor: factor, range: lowest ... Self.maxZoom))
            #endif
        case .flipCamera:
            guard !isRecording else {
                showNotice("Stop the recording to switch cameras.")
                return
            }
            flipCamera()
        case .photoMode:
            #if RWATER
            selectMode(.photo)
            #else
            if isRecording {
                if phase == .videoRecording { shutterTapped() }
            } else { selectMode(.photo) }
            #endif
        case .videoMode:
            if !isRecording { selectMode(.video) }
        case .shutter:
            shutterTapped()
        }
    }

    /// Shows `text` over the viewfinder for a few seconds.
    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    func selectZoom(_ stop: ZoomStop) {
        #if RWATER
        guard !isCapturing, !isPreparing, !isConfiguring else { pendingZoomIntent = .stop(stop); return }
        if !isSingleCamera, lens != .front, stop.lens != .front {
            let target = min(max(zoomValue(stop), nativeZoomRange.lowerBound), nativeZoomRange.upperBound)
            let previous = digitalZoom
            digitalZoom = target / zoomValue(ZoomStop(lens: stop.lens, label: ""))
            if stop.lens != lens, !send(.updateZoomLens(stop.lens)) { digitalZoom = previous; return }
            controller.setZoom(lens: stop.lens, digital: digitalZoom, move: .glide)
            zoomFactor = digitalZoom
            updateZoomReading()
            return
        }
        #endif
        #if RWATER
        if isRecording, stop.lens != lens {
            let target = zoomValue(stop)
            if target < zoomRange.lowerBound { showNotice("Stop recording to switch to a wider lens.") }
            else { setContinuousZoom(target) }
            return
        }
        #endif
        // Past 60 fps only the main camera runs, so the other lenses are out of reach until the rate comes down.
        #if !RWATER
        if mode == .video, lens != .front, machine.configuration.format.fps > FormatChooser.highFrameRate, stop.lens != .wide {
            showNotice("\(Self.describe(machine.configuration.format)) runs on the main camera only. Lower the frame rate to switch lenses.")
            return
        }
        #endif
        let previousZoom = digitalZoom
        digitalZoom = stop.digitalZoom
        if stop.lens != lens {
            guard send(.switchDevice(stop.lens)) else {
                digitalZoom = previousZoom
                return
            }
            #if RWATER
            // applyConfig sets the new camera's zoom; never ramp the previous camera before the input swap.
            zoomFactor = digitalZoom
            updateZoomReading()
            return
            #endif
        }
        // The back cameras are one virtual device, so changing lens is only a zoom change. Apply it at once
        // instead of waiting for the session to be reconfigured.
        controller.setZoom(lens: stop.lens, digital: stop.digitalZoom, move: .glide)
        zoomFactor = stop.digitalZoom
        updateZoomReading()
    }

    /// The zoom in the chips' units (the wide lens is 1), what the lens in use and its digital zoom make.
    var absoluteZoom: Double {
        zoomValue(ZoomStop(lens: lens, digitalZoom: digitalZoom, label: ""))
    }

    private func zoomValue(_ stop: ZoomStop) -> Double {
        #if RWATER
        return stop.factor(focalLengths: focalLengths, normalize: false)
        #else
        return stop.factor(focalLengths: focalLengths)
        #endif
    }

    /// A pinch sets the zoom in the chips' units. The digital zoom on the lens in use follows, and the
    /// camera switches lenses itself where the zoom passes them, so the chips show the value as it goes.
    func setContinuousZoom(_ zoom: Double) {
        #if RWATER
        guard !isCapturing, !isPreparing, !isConfiguring else { pendingZoomIntent = .continuous(zoom); return }
        #endif
        #if RWATER
        guard zoom.isFinite, zoom > 0 else { return }
        let target = min(max(zoom, zoomRange.lowerBound), zoomRange.upperBound)
        guard abs(log2(target / absoluteZoom)) >= 0.002 else { return }
        #else
        let lowest = zoomStops.map { zoomValue($0) }.min() ?? 1
        let target = min(max(zoom, lowest), Self.maxZoom)
        #endif
        // On a single camera nothing hands the lenses over, so a pinch swaps to the lens the zoom has reached (not
        // while recording: swapping cameras would stall the recording).
        if isSingleCamera, !isRecording, lens != .front, let next = lensReached(by: target), next != lens {
            digitalZoom = target / zoomValue(ZoomStop(lens: next, label: ""))
            zoomFactor = digitalZoom
            if send(.switchDevice(next)) {
                #if !RWATER
                controller.setZoom(lens: next, digital: digitalZoom, move: .jump)
                #endif
                updateZoomReading()
                return
            }
        }
        #if RWATER
        if !isSingleCamera, lens != .front, let next = lensReached(by: target), next != lens {
            guard send(.updateZoomLens(next)) else { return }
        }
        #endif
        let lensFactor = zoomValue(ZoomStop(lens: lens, label: ""))
        digitalZoom = min(target / lensFactor, maximumDigitalZoom)
        zoomFactor = digitalZoom
        controller.setZoom(lens: lens, digital: digitalZoom, move: .follow)
        updateZoomReading()
    }

    /// The lens a zoom has reached: the longest one at or under it, with a little give so a pinch that hovers on a
    /// lens's own zoom does not swap back and forth. Nil when the current lens already fits.
    private func lensReached(by zoom: Double) -> LensID? {
        #if RWATER
        let lenses = Array(Set(zoomStops.map(\.lens))).filter { $0 != .front }
        #else
        let lenses = focalLengths.keys.filter { $0 != .front }
        #endif
        let factor: (LensID) -> Double = { self.zoomValue(ZoomStop(lens: $0, label: "")) }
        let current = factor(lens)
        #if RWATER
        let releaseThreshold = current * 0.97
        #else
        let releaseThreshold = current - 0.04
        #endif
        if zoom < releaseThreshold {
            return lenses.filter { factor($0) <= zoom + 0.001 }.max { factor($0) < factor($1) } ?? lenses.min { factor($0) < factor($1) }
        }
        return lenses.filter { factor($0) > current + 0.001 && factor($0) <= zoom }.max { factor($0) < factor($1) }
    }

    /// The most the camera zooms to, the same cap the capture session puts on the device.
    private static let maxZoom = 30.0

    private func updateZoomReading() {
        #if RWATER
        zoomReading = ZoomStop.reading(zoom: absoluteZoom, stops: zoomStops, focalLengths: focalLengths, normalize: false)
        #else
        zoomReading = ZoomStop.reading(zoom: absoluteZoom, stops: zoomStops, focalLengths: focalLengths)
        #endif
    }

    func flipCamera() {
        #if RWATER
        guard !isCapturing, !isPreparing, !isConfiguring else { return }
        #endif
        let target: LensID = lens == .front ? .wide : .front
        let previousZoom = digitalZoom
        digitalZoom = 1
        if !send(.switchDevice(target)) { digitalZoom = previousZoom }
    }

    func setEV(_ value: Double) {
        evBias = EVScale.snapped(value)
        controller.setExposureBias(evBias)
    }

    func toggleLock() {
        isAELocked.toggle()
        controller.setLocked(isAELocked)
    }

    /// Manual focus at a lens position 0 (close) ... 1 (far); nil gives focus back to the camera.
    private(set) var manualFocus: Double?

    func focusInternals() -> [String] { controller.focusInternals() }

    func setManualFocus(_ position: Double?) {
        #if RWATER
        guard position == nil || supportsManualFocus else { showNotice("Ручной фокус недоступен на этой камере."); return }
        guard !isRecording || manualFocus == nil else {
            showNotice("Остановите запись, чтобы сменить ручной фокус.")
            return
        }
        let changesRouting = (manualFocus == nil) != (position == nil)
        #endif
        manualFocus = position.map { min(max($0, 0), 1) }
        controller.setManualFocus(manualFocus.map { Float($0) })
        #if RWATER
        if changesRouting { refreshConfiguration() }
        #endif
    }

    /// `point` is normalized (0...1, origin top-left) inside the visible, cropped viewfinder.
    func focus(atNormalized point: CGPoint) {
        #if RWATER
        guard manualFocus == nil else { return }
        if usesNativePreview {
            let layer = controller.nativePreviewLayer
            let location = CGPoint(x: point.x * layer.bounds.width, y: point.y * layer.bounds.height)
            controller.focus(at: layer.captureDevicePointConverted(fromLayerPoint: location), lockAfter: isAELocked)
            return
        }
        #endif
        guard let geometry = controller.hub.currentGeometry else { return }
        var x = point.x
        if mirrorsOutput { x = 1 - x }
        let frameX = (CGFloat(geometry.crop.x) + x * CGFloat(geometry.crop.width)) / geometry.source.width
        let frameY = (CGFloat(geometry.crop.y) + point.y * CGFloat(geometry.crop.height)) / geometry.source.height
        // The frame is the sensor turned clockwise by the rotation angle; focus points are in sensor space.
        let sensor: CGPoint = switch Int(rotationAngle) {
        case 0: CGPoint(x: frameX, y: frameY)
        case 180: CGPoint(x: 1 - frameX, y: 1 - frameY)
        case 270: CGPoint(x: 1 - frameY, y: frameX)
        default: CGPoint(x: frameY, y: 1 - frameX)
        }
        controller.focus(at: sensor, lockAfter: isAELocked)
    }

    func shutterTapped() {
        #if RWATER
        guard access == .granted else { return }
        guard isRunning || isPreparing else { showNotice("Camera is not ready."); return }
        if isPreparing || reconfigurationTask != nil || [.reconfiguringMode, .reconfiguringVideoFormat, .reconfiguringLens].contains(phase) {
            captureIntents.requestShutter()
            return
        }
        #endif
        switch mode {
        case .photo:
            if countdown != nil {
                countdownTask?.cancel()
                countdown = nil
                return
            }
            #if RWATER
            if isCapturing || !photoReady {
                captureIntents.requestShutter()
                return
            }
            #endif
            guard phase == .idle, !isCapturing else { return }
            let seconds = settings.timer.seconds
            if seconds > 0 {
                startCountdown(seconds)
            } else {
                performCapture()
            }
        case .video:
            if phase == .videoRecording {
                send(.stopRecordingTap)
            } else if phase == .idle {
                #if RWATER
                if let reason = recordingBlockReason { showNotice(reason); return }
                #endif
                send(.startRecordingTap)
            }
        }
    }

    // MARK: State machine plumbing

    @discardableResult
    private func send(_ event: CameraEvent) -> Bool {
        do {
            let effects = try machine.handle(event)
            effects.forEach(run)
            return true
        } catch {
            return false
        }
    }

    private func run(_ effect: CameraEffect) {
        switch effect {
        case .reconfigureSessionToMode, .reconfigureSessionToVideoFormat, .reconfigureSessionToDevice:
            reconfigure()
        case .startVideoRecording:
            beginRecording()
        case .stopVideoRecording:
            endRecording()
        }
    }

    private func refreshConfiguration() {
        #if RWATER
        reconfigure()
        #else
        Task { await applyConfig() }
        #endif
    }

    #if RWATER
    private func drainZoomIntent() {
        guard isRunning, !isPreparing, !isConfiguring, !isCapturing, reconfigurationTask == nil,
              let intent = pendingZoomIntent else { return }
        pendingZoomIntent = nil
        switch intent {
        case .stop(let stop): selectZoom(stop)
        case .continuous(let target): setContinuousZoom(target)
        }
    }

    private func drainCaptureIntents() {
        guard isRunning, !isPreparing, reconfigurationTask == nil,
              let action = captureIntents.next(mode: mode, phase: phase, capturing: isCapturing,
                                               shutterReady: mode != .photo || photoReady) else { return }
        switch action {
        case .switchMode(let requested): changeMode(requested)
        case .shutter: shutterTapped()
        case .stopRecording: send(.stopRecordingTap)
        }
    }
    #endif

    private func reconfigure() {
        #if RWATER
        configurationPending = true
        guard reconfigurationTask == nil else { return }
        isConfiguring = true
        let generation = lifecycleGeneration
        reconfigurationTask = Task {
            let blur = Task {
                try? await Task.sleep(for: .milliseconds(90))
                if !Task.isCancelled { showsSwitchBlur = true }
            }
            defer {
                blur.cancel()
                showsSwitchBlur = false
                reconfigurationTask = nil
                isConfiguring = false
                if generation == lifecycleGeneration {
                    send(.reconfigurationSessionDidFinish)
                    drainZoomIntent()
                    drainCaptureIntents()
                }
            }
            while configurationPending, generation == lifecycleGeneration, !Task.isCancelled {
                configurationPending = false
                let configuration = Self.performance.beginInterval("Camera transition")
                let info = await applyConfig()
                if showsSwitchBlur || info.didReconfigure { await waitForFreshFrames() }
                Self.performance.endInterval("Camera transition", configuration)
            }
        }
        #else
        send(.reconfigurationSessionDidStart)
        Task {
            if mode == .video { _ = await controller.requestMicrophoneAccess() }
            // Only blur when the switch is slow enough to notice.
            let blur = Task {
                try? await Task.sleep(for: .milliseconds(90))
                if !Task.isCancelled { showsSwitchBlur = true }
            }
            let info = await applyConfig()
            if info.didReconfigure { await waitForFreshFrames() }
            blur.cancel()
            showsSwitchBlur = false
            send(.reconfigurationSessionDidFinish)
        }
        #endif
    }

    /// After a rebuild the first frames can still be dark or mid-exposure, so wait for a few.
    private func waitForFreshFrames() async {
        let start = controller.hub.frameCount
        #if RWATER
        for _ in 0 ..< 45 {
            if Task.isCancelled || controller.hub.frameCount > start { return }
            try? await Task.sleep(for: .milliseconds(8))
        }
        #else
        for _ in 0 ..< 60 {
            if controller.hub.frameCount >= start + 3 { return }
            try? await Task.sleep(for: .milliseconds(16))
        }
        #endif
    }

    /// Apple Log depends only on the setting, mode and camera, never on the preset, so switching presets
    /// never rebuilds the session.
    private var wantsAppleLog: Bool {
        #if RWATER
        settings.appleLogVideo && mode == .video && (lens != .front || settings.videoOpenGate)
        #else
        settings.appleLogVideo && mode == .video && lens != .front
        #endif
    }

    private func reapplyIfAppleLogChanged() {
        guard mode == .video, !isRecording, wantsAppleLog != appleLogRequested else { return }
        refreshConfiguration()
    }

    @discardableResult
    private func applyConfig() async -> CaptureSessionController.DeviceInfo {
        appleLogRequested = wantsAppleLog
        #if RWATER
        let separateCameras = settings.separateCameras || manualFocus != nil
        let preferLog2 = true
        let photoResolution = UnderwaterProfile.photoResolution(for: settings)
        #else
        let separateCameras = settings.separateCameras
        let preferLog2 = settings.appleLog2
        let photoResolution = settings.photoResolution
        #endif
        let config = CaptureSessionController.Config(
            lens: machine.configuration.lens,
            mode: machine.configuration.mode,
            format: machine.configuration.format,
            stabilization: settings.videoStabilization,
            appleLog: appleLogRequested,
            appleLog2: preferLog2,
            digitalZoom: digitalZoom,
            exposureBias: evBias,
            wantsRAW: settings.capturesRAW,
            rawFormat: settings.rawFormat,
            photoResolution: photoResolution,
            motion: settings.autoMotion && machine.configuration.mode == .video,
            separateCameras: separateCameras,
            autoMacro: settings.autoMacro
        )
        #if RWATER
        let attemptsLogOpenGate = config.mode == .video && config.format.openGate && config.appleLog
        logOpenGateReady = false
        let attempt = attemptsLogOpenGate ? beginLogOpenGateAttempt() : nil
        #endif
        let info = await controller.apply(config)
        activeVideoFormat = info.effectiveFormat ?? machine.configuration.format
        #if RWATER
        usesNativePreview = info.usesNativePreview
        whiteBalanceHeld = info.whiteBalanceHeld
        if let configuredLens = info.configuredLens, configuredLens != lens, lens == config.lens {
            machine.confirmRearLens(configuredLens)
            digitalZoom = 1
        }
        if let effective = info.effectiveFormat, !config.format.openGate, effective != config.format, info.budgetFallback == nil {
            showNotice("Using \(Self.describe(effective)) on this camera.")
            onFormatFallback?(effective)
        }
        #endif
        isSingleCamera = info.singleCamera
        maximumDigitalZoom = info.maxDigitalZoom
        if let range = info.zoomRange { nativeZoomRange = range }
        supportsManualFocus = info.supportsManualFocus
        #if RWATER
        if !supportsManualFocus, manualFocus != nil { manualFocus = nil; controller.setManualFocus(nil) }
        #endif
        #if RWATER
        availablePhotoResolutions = [.mp12] + (info.supports24MP ? [.mp24] : []) + (info.supports48MP ? [.mp48] : [])
        openGateFrameRates = info.openGateFrameRates
        openGateLogFrameRates = info.openGateLogFrameRates
        openGateLenses = info.openGateLenses
        if mode == .photo {
            activePhotoResolution = info.photoResolution
            if activePhotoResolution != config.photoResolution, !settings.capturesRAW || info.rawAvailable {
                let format = UnderwaterPhotoFormat(settings: settings)
                showNotice("На этом объективе используется \(format.label) \(activePhotoResolution.label).")
            }
        }
        digitalZoom = min(digitalZoom, maximumDigitalZoom)
        #else
        availablePhotoResolutions = info.supports48MP ? [.mp12, .mp48] : [.mp12]
        #endif
        focalLengths = info.focalLengths
        rawAvailable = info.rawAvailable
        appleLogActive = info.appleLogActive
        appleLog2Active = info.appleLog2Active
        if !info.frameRates.isEmpty { frameRates = info.frameRates }
        settleRotation(deviceID: info.deviceID)
        syncExposure()
        // Apple Log asked for, but the selected camera/format cannot deliver it: say so once.
        #if RWATER
        if appleLogRequested, !config.format.openGate, !info.appleLogActive, info.budgetFallback == nil {
            let note = "Apple Log недоступен на этой камере при \(Self.describe(activeVideoFormat)). Записывается SDR без LUT."
            if lastLogNote != note { showNotice(note) }
            lastLogNote = note
        } else { lastLogNote = nil }
        #else
        if appleLogRequested, !info.appleLogActive, info.budgetFallback == nil, config.format.fps > FormatChooser.highFrameRate {
            let note = "This iPhone has no Apple Log format at \(Self.describe(config.format)), so it is recorded with the preset. Pick a lower frame rate for Log."
            if lastLogNote != note { message = note }
            lastLogNote = note
        } else {
            lastLogNote = nil
        }
        #endif
        if let fallback = info.budgetFallback {
            let load = info.budgetCost.map { " (load \(String(format: "%.2f", $0)), the limit is 1)" } ?? ""
            #if RWATER
            showNotice("Камера использует \(Self.describe(fallback)).")
            if !config.format.openGate { onFormatFallback?(fallback) }
            #else
            message = "\(Self.describe(config.format)) is more than the camera can run here\(load), so \(Self.describe(fallback)) is used."
            onFormatFallback?(fallback)
            #endif
        }
        refreshStops()
        updateHub()
        #if RWATER
        syncClippingMeter()
        if let attempt {
            await finishLogOpenGateAttempt(attempt, info: info)
        }
        #endif
        return info
    }

    #if RWATER
    private func beginLogOpenGateAttempt() -> UUID {
        let attempt = UUID()
        if let logOpenGateRecoveryURL { try? Data().write(to: logOpenGateRecoveryURL, options: .atomic) }
        logOpenGateAttempt = attempt
        return attempt
    }

    private func finishLogOpenGateAttempt(_ attempt: UUID, info: CaptureSessionController.DeviceInfo) async {
        guard logOpenGateAttempt == attempt, !Task.isCancelled else { return }
        if let format = info.effectiveFormat, format.openGate, info.appleLogActive {
            let firstFrame = controller.hub.openGateLogFrameCount
            for _ in 0 ..< 60 {
                guard logOpenGateAttempt == attempt, !Task.isCancelled else { return }
                if controller.hub.hasFullSizeLogFrame(after: firstFrame, format: format) {
                    logOpenGateReady = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        guard logOpenGateAttempt == attempt, !Task.isCancelled else { return }
        // An unsupported combination with a running fallback preview completed safely too.
        if logOpenGateReady || (info.deviceID != nil && info.effectiveFormat?.openGate != true) {
            if let logOpenGateRecoveryURL { try? FileManager.default.removeItem(at: logOpenGateRecoveryURL) }
            logOpenGateAttempt = nil
        }
    }
    #endif

    /// "4K 120 fps".
    private static func describe(_ format: VideoFormat) -> String {
        if format.openGate { return "\(format.width)×\(format.height) \(format.fps) fps" }
        return "\(format.width >= 3840 ? "4K" : "\(format.height)p") \(format.fps) fps"
    }

    /// Back cameras turn a quarter turn to stand upright. Front cameras are measured with a rotation
    /// coordinator while the phone is upright, since newer ones (the square sensor of iPhone 17) are mounted
    /// differently; and if their frames still arrive lying down, they are turned a quarter turn back.
    private func settleRotation(deviceID: String?) {
        guard let deviceID, let device = AVCaptureDevice(uniqueID: deviceID) else { return }
        if let known = portraitAngles[deviceID] {
            rotationAngle = known
            return
        }
        guard device.position == .front else {
            rotationAngle = 90
            return
        }
        var angle: CGFloat = 90
        if deviceOrientation == .portrait {
            let measured = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil).videoRotationAngleForHorizonLevelCapture
            angle = Self.quarterTurn(measured)
        }
        apply(angle: angle, deviceID: deviceID, remember: deviceOrientation == .portrait)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, self.lens == .front, let geometry = self.controller.hub.currentGeometry,
                  geometry.source.width > geometry.source.height * 1.05 else { return }
            self.apply(angle: Self.quarterTurn(angle - 90), deviceID: deviceID, remember: true)
        }
    }

    private func apply(angle: CGFloat, deviceID: String, remember: Bool) {
        if remember { portraitAngles[deviceID] = angle }
        rotationAngle = angle
        controller.setPortraitAngle(angle, deviceID: deviceID)
    }

    /// 0, 90, 180 or 270.
    private static func quarterTurn(_ angle: CGFloat) -> CGFloat {
        let turns = Int((angle / 90).rounded()) % 4
        return CGFloat((turns + 4) % 4 * 90)
    }

    private func refreshStops() {
        if lens == .front {
            #if RWATER
            zoomStops = [ZoomStop(lens: .front, label: "1")]
            zoomFactor = digitalZoom
            updateZoomReading()
            #else
            zoomStops = []
            zoomReading = ZoomStop.Reading(stop: nil, live: nil)
            #endif
            return
        }
        #if RWATER
        let stops = ZoomStop.photoStops(focalLengths: focalLengths, digital: .x2, normalize: false)
        zoomStops = mode == .video && activeVideoFormat.openGate && isSingleCamera && !openGateLenses.isEmpty
            ? stops.filter { openGateLenses.contains($0.lens) }
            : stops
        #else
        zoomStops = mode == .photo
            ? ZoomStop.photoStops(focalLengths: focalLengths, digital: settings.digitalZoomStop)
            : ZoomStop.videoStops(focalLengths: focalLengths)
        #endif
        zoomFactor = digitalZoom
        updateZoomReading()
    }

    private var mirrorsOutput: Bool { lens == .front && settings.mirrorFrontCamera }

    /// 10-bit Apple Log frames pick the Apple Log look by themselves. If the camera can only deliver
    /// Apple Log as BGRA, every video frame is log while it is active.
    private func updateHub() {
        let look: FilmLook
        let logLook = appleLog2Active ? (looks.appleLog2 ?? looks.appleLog) : looks.appleLog
        if mode == .photo {
            look = looks.photo
        } else if appleLogActive, let logLook {
            look = logLook
        } else {
            look = looks.video
        }
        #if RWATER
        // Photo and Log can change source encoding. Never mix a look for the old encoding into new frames.
        let crossfade = false
        let aspect: AspectOption? = mode == .photo ? settings.aspect : (activeVideoFormat.openGate ? nil : .ratio16x9)
        let nativePreview = usesNativePreview
        #else
        let crossfade = true
        let aspect: AspectOption? = mode == .photo ? settings.aspect : .ratio16x9
        let nativePreview = false
        #endif
        controller.hub.configure(
            look: look,
            logLook: mode == .video ? logLook : nil,
            aspect: aspect,
            mirror: mirrorsOutput,
            crossfade: crossfade,
            nativePreview: nativePreview
        )
        // 4K at 120 fps cannot be graded twice per frame, so the viewfinder runs at 30 while recording is whole.
        #if RWATER
        controller.hub.setPreviewRate(mode == .video && appleLogActive && activeVideoFormat.openGate ? 24 : 0)
        #else
        controller.hub.setPreviewRate(mode == .video && settings.videoFPS > FormatChooser.highFrameRate ? 30 : 0)
        #endif
    }

    // MARK: Photo

    private func startCountdown(_ seconds: Int) {
        countdownTask = Task { [weak self] in
            var remaining = seconds
            while remaining > 0 {
                guard let self else { return }
                self.countdown = remaining
                Haptics.impact(.light)
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled {
                    self.countdown = nil
                    return
                }
                remaining -= 1
            }
            self?.countdown = nil
            self?.performCapture()
        }
    }

    private func performCapture() {
        isCapturing = true
        Haptics.impact(.medium)
        let mirror = mirrorsOutput
        let aspect = settings.aspect
        let heldAs = deviceOrientation
        let expectsRAW = settings.capturesRAW
        let rawFormat = settings.rawFormat
        #if RWATER
        let quality: PhotoCaptureQuality? = UnderwaterProfile.photoQuality(for: settings)
        let nativeOrientation: DeviceOrientation? = heldAs
        let expectsDeferredPhoto = !expectsRAW && settings.photoResolution == .mp24 && activePhotoResolution == .mp24
        let expects48MPProRAW = expectsRAW && rawFormat == .proRAW && activePhotoResolution == .mp48
        let capture = Self.performance.beginInterval("Shutter to capture")
        #else
        let quality: PhotoCaptureQuality? = nil
        let nativeOrientation: DeviceOrientation? = nil
        #endif
        controller.capturePhoto(flash: settings.flash, wantsRAW: expectsRAW, rawFormat: rawFormat, quality: quality, nativeOrientation: nativeOrientation, mirror: mirror) { [weak self] outcome in
            Task { @MainActor in
                #if RWATER
                Self.performance.endInterval("Shutter to capture", capture)
                #endif
                guard let self else { return }
                self.isCapturing = false
                #if RWATER
                defer { self.drainZoomIntent(); self.drainCaptureIntents() }
                if expectsRAW, outcome.raw == nil {
                    self.message = outcome.rawNote ?? outcome.error?.localizedDescription ?? "Не удалось снять \(rawFormat.label)."
                    return
                }
                #endif
                if outcome.raw == nil, outcome.processed == nil, outcome.deferredProxy == nil {
                    self.message = outcome.error?.localizedDescription ?? "The photo could not be captured."
                    return
                }
                #if RWATER
                if expectsDeferredPhoto, outcome.deferredProxy == nil {
                    self.showNotice("Для этого кадра iPhone выбрал меньшее разрешение.")
                }
                if expects48MPProRAW, let pixels = outcome.rawPixelCount, pixels < 30_000_000 {
                    self.showNotice("Для этого кадра iPhone сохранил ProRAW с меньшим разрешением.")
                }
                #endif
                self.onPhoto?(PhotoResult(
                    raw: outcome.raw,
                    processed: outcome.processed,
                    aspect: aspect,
                    mirror: nativeOrientation == nil ? mirror : false,
                    date: Date(),
                    orientation: nativeOrientation == nil ? heldAs : .portrait,
                    deferredProxy: outcome.deferredProxy,
                    rawFormat: outcome.raw == nil ? nil : rawFormat
                ))
                if let note = outcome.rawNote { self.message = "RAW not saved: \(note)" }
            }
        }
    }

    // MARK: Video

    private func beginRecording() {
        controller.setRecordingLocks(exposure: settings.lockExposureWhileRecording, whiteBalance: settings.lockWhiteBalanceWhileRecording)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString).mov")
        #if RWATER
        recordingKeepsLog = appleLogActive
        let style = FrameHub.RecordingStyle.original
        #else
        let style = FrameHub.RecordingStyle.preview
        recordingKeepsLog = appleLogActive && !settings.instantGrade
        #endif
        recordingIsLog2 = recordingKeepsLog && appleLog2Active
        #if RWATER
        let bitrate = settings.videoBitrate
        #else
        let bitrate = VideoBitrate.automatic
        #endif
        controller.startRecording(url: url, fps: activeVideoFormat.fps, quarterTurns: deviceOrientation.quarterTurns, keepsLog: recordingKeepsLog, bitrate: bitrate, style: style) { [weak self] in
            Task { @MainActor in self?.recordingDidStart() }
        } onFail: { [weak self] error in
            Task { @MainActor in self?.recordingDidFail(error) }
        }
        #if RWATER
        recordingWatchdog?.cancel()
        recordingWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, self.phase == .startingRecording else { return }
            self.controller.stopRecording { [weak self] _, _ in
                Task { @MainActor in self?.recordingDidFail(RecorderError.noFrames) }
            }
        }
        #endif
    }

    private func recordingDidFail(_ error: Error) {
        controller.setRecordingLocks(exposure: false, whiteBalance: false)
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStart = nil
        message = error.localizedDescription
        send(.videoRecordingDidFinish)
        #if RWATER
        recordingWatchdog?.cancel()
        captureIntents.clear()
        #endif
    }

    private func recordingDidStart() {
        #if RWATER
        recordingWatchdog?.cancel()
        #endif
        send(.videoRecordingDidStart)
        recordingSeconds = 0
        recordingStart = Date()
        recordingTimer?.invalidate()
        #if RWATER
        let timerInterval = 1.0
        #else
        let timerInterval = 0.2
        #endif
        recordingTimer = Timer.scheduledTimer(withTimeInterval: timerInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.recordingStart else { return }
                self.recordingSeconds = Date().timeIntervalSince(start)
            }
        }
    }

    private func endRecording() {
        controller.setRecordingLocks(exposure: false, whiteBalance: false)
        controller.stopRecording { [weak self] url, error in
            Task { @MainActor in
                guard let self else { return }
                self.recordingTimer?.invalidate()
                self.recordingTimer = nil
                self.recordingStart = nil
                #if RWATER
                defer { self.drainCaptureIntents() }
                #endif
                self.send(.videoRecordingDidFinish)
                if let url {
                    self.onVideo?(url, self.recordingKeepsLog, self.recordingIsLog2)
                } else if let error {
                    self.message = error.localizedDescription
                }
            }
        }
    }
}
