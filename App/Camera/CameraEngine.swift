import AVFoundation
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

    enum Source: Equatable {
        case photo, sdr, log, log2
    }

    var source: Source {
        if mode == .photo { return .photo }
        if appleLog2Active { return .log2 }
        return appleLogActive ? .log : .sdr
    }

    struct PhotoResult {
        let trace: String
        let shutterTime: TimeInterval
        var pendingDNG: Task<Data?, Never>?
        var raw: Data?
        var processed: Data?
        var proRAW: Bool
        let flashMeter: FlashMeter?
        var crop: PhotoCrop
        var aspect: AspectOption
        var mirror: Bool
        var date: Date
        /// How the phone was held when the shutter was pressed.
        var orientation: DeviceOrientation = .portrait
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
    @ObservationIgnored private var look = FilmLook.identity
    @ObservationIgnored private var lookSource: Source?
    @ObservationIgnored var onSourceChanged: (() -> Void)?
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

    @ObservationIgnored private var maximumDigitalZoom = 30.0
    @ObservationIgnored private var nativeZoomRange: ClosedRange<Double> = 1 ... 30
    @ObservationIgnored private var queuedZoom: ZoomStop?
    @ObservationIgnored private var queuedPinch: Double?
    @ObservationIgnored private var recordingLenses: Set<LensID> = []

    private func drainZoom() {
        guard phase == .idle || phase == .videoRecording else { return }
        let stop = queuedZoom, pinch = queuedPinch
        queuedZoom = nil
        queuedPinch = nil
        if let stop { selectZoom(stop) }
        else if let pinch { setContinuousZoom(pinch) }
    }

    private(set) var activeVideoFormat = VideoFormat.hd1080p30

    var displayLayer: AVSampleBufferDisplayLayer { controller.hub.displayLayer }

    init(settings: AppSettings) {
        self.settings = settings
        machine = CameraStateMachine(configuration: CameraConfiguration(
            mode: settings.lastCaptureMode,
            format: settings.videoFormat,
            lens: .wide
        ))
    }

    // MARK: Lifecycle

    func start() async {
        Diagnostics.log("camera.start")
        guard await controller.requestVideoAccess() else {
            Diagnostics.log("camera.access_denied")
            access = .denied
            return
        }
        access = .granted
        if mode == .video { _ = await controller.requestMicrophoneAccess() }
        await applyConfig()
    }

    func stop() {
        Diagnostics.log("camera.stop")
        countdownTask?.cancel()
        controller.stop()
    }

    func setLook(_ look: FilmLook, for encoding: Source) {
        guard encoding == source else { return }
        let sameSource = lookSource == encoding
        self.look = look
        lookSource = encoding
        updateHub(crossfade: sameSource)
    }

    func update(settings new: AppSettings) {
        let old = settings
        settings = new
        var previous = old
        previous.selectedPresetID = new.selectedPresetID
        // changeMode already scheduled the session update before persisting this field.
        previous.lastCaptureMode = new.lastCaptureMode
        if new == previous { return }
        if new.videoFormat != old.videoFormat, !isRecording {
            send(.updateVideoConfiguration(new.videoFormat))
        } else if new.autoMotion != old.autoMotion, mode == .video, lens != .front, !isRecording,
                  !wantsAppleLog, !new.separateCameras, activeVideoFormat.fps <= FormatChooser.highFrameRate {
            // Only ordinary SDR needs an input swap. Log, separate and high-speed capture
            // already use a physical camera. Leave their running session alone.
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

    /// Video mode reads shutter and ISO out, and AutoMotion runs there when it is on. The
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
        controller.setExposureMonitor(
            video: mode == .video,
            autoMotion: settings.autoMotion,
            fps: activeVideoFormat.fps,
            holdsShutter: true,
            ettr: mode == .video && appleLogActive ? settings.logETTR : 0,
            meterFlash: mode == .photo && lens != .front && settings.flash != .off
        )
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
        changeMode(new)
    }

    private func changeMode(_ new: CaptureMode) {
        guard !isRecording, new != mode else { return }
        let previousZoom = digitalZoom
        digitalZoom = 1
        if send(.switchMode(new)) {
            // Crop and look follow at once; when photo and video share a format this is the whole switch.
            refreshStops()
            updateHub()
            onModeChanged?(new)
        } else {
            digitalZoom = previousZoom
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
        // Past 60 fps only the main camera runs, so the other lenses are out of reach until the rate comes down.
        if mode == .video, lens != .front, activeVideoFormat.fps > FormatChooser.highFrameRate, stop.lens != .wide {
            showNotice("\(Self.describe(machine.configuration.format)) runs on the main camera only. Lower the frame rate to switch lenses.")
            return
        }
        guard phase == .idle || phase == .videoRecording else {
            queuedZoom = stop
            queuedPinch = nil
            return
        }
        let changesInput = isSingleCamera && stop.lens != lens
        if changesInput && isRecording && !recordingLenses.contains(stop.lens) {
            showNotice("This lens cannot keep the recording profile and frame rate.")
            return
        }
        let previousZoom = digitalZoom
        digitalZoom = stop.digitalZoom
        if stop.lens != lens {
            let event: CameraEvent = changesInput ? .switchDevice(stop.lens) : .updateZoomLens(stop.lens)
            guard send(event) else {
                digitalZoom = previousZoom
                return
            }
        }
        // An input swap applies its own zoom. Never ramp the outgoing lens.
        if !changesInput && !usesBayerCrop { controller.setZoom(lens: stop.lens, digital: digitalZoom, move: .glide) }
        zoomFactor = digitalZoom
        updateZoomReading()
    }

    /// The zoom in the chips' units (the wide lens is 1), what the lens in use and its digital zoom make.
    var absoluteZoom: Double {
        zoomValue(ZoomStop(lens: lens, digitalZoom: digitalZoom, label: ""))
    }

    private func zoomValue(_ stop: ZoomStop) -> Double {
        return stop.factor(focalLengths: focalLengths, normalize: false)
    }

    /// A pinch sets the zoom in the chips' units. The digital zoom on the lens in use follows, and the
    /// camera switches lenses itself where the zoom passes them, so the chips show the value as it goes.
    func setContinuousZoom(_ zoom: Double) {
        guard zoom.isFinite, zoom > 0 else { return }
        guard phase == .idle || phase == .videoRecording else {
            queuedPinch = zoom
            queuedZoom = nil
            return
        }
        let physical = isSingleCamera || lens == .front
        let canSwap = physical && !isRecording && lens != .front &&
            (mode == .photo || activeVideoFormat.fps <= FormatChooser.highFrameRate)
        let low = canSwap ? (focalLengths.values.min() ?? 24) / 24 : nativeZoomRange.lowerBound
        let high = canSwap ? Self.maxZoom : nativeZoomRange.upperBound
        let target = min(max(zoom, low), high)
        guard abs(log2(target / absoluteZoom)) >= 0.002 else { return }
        if lens != .front, let next = lensReached(by: target), next != lens {
            if canSwap {
                let base = zoomValue(ZoomStop(lens: next, label: ""))
                selectZoom(ZoomStop(lens: next, digitalZoom: target / base, label: ""))
                return
            } else if !physical {
                guard send(.updateZoomLens(next)) else { return }
            }
        }
        let factor = zoomValue(ZoomStop(lens: lens, label: ""))
        digitalZoom = target / factor
        if usesBayerCrop { digitalZoom = min(max(1, digitalZoom), 4) }
        else if physical { digitalZoom = min(max(1, digitalZoom), maximumDigitalZoom) }
        zoomFactor = digitalZoom
        if !usesBayerCrop { controller.setZoom(lens: lens, digital: digitalZoom, move: .follow) }
        updateZoomReading()
    }

    /// The lens a zoom has reached: the longest one at or under it, with a little give so a pinch that hovers on a
    /// lens's own zoom does not swap back and forth. Nil when the current lens already fits.
    private func lensReached(by zoom: Double) -> LensID? {
        let lenses = focalLengths.keys.filter { $0 != .front }
        let factor: (LensID) -> Double = { self.zoomValue(ZoomStop(lens: $0, label: "")) }
        let current = factor(lens)
        let releaseThreshold = isSingleCamera ? current * 0.94 : current
        if zoom < releaseThreshold {
            return lenses.filter { factor($0) <= zoom + 0.001 }.max { factor($0) < factor($1) } ?? lenses.min { factor($0) < factor($1) }
        }
        return lenses.filter { factor($0) > current + 0.001 && factor($0) <= zoom }.max { factor($0) < factor($1) }
    }

    /// The most the camera zooms to, the same cap the capture session puts on the device.
    private static let maxZoom = 30.0

    private func updateZoomReading() {
        zoomReading = ZoomStop.reading(zoom: absoluteZoom, stops: zoomStops, focalLengths: focalLengths, normalize: false)
    }

    @ObservationIgnored private var returnCamera: (lens: LensID, zoom: Double) = (.wide, 1)

    func flipCamera() {
        guard !isRecording, phase == .idle else { return }
        if lens != .front { returnCamera = (lens, digitalZoom) }
        let target: LensID = lens == .front ? returnCamera.lens : .front
        let previousZoom = digitalZoom
        queuedZoom = nil
        queuedPinch = nil
        digitalZoom = lens == .front ? returnCamera.zoom : 1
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

    /// `point` is normalized (0...1, origin top-left) inside the visible, cropped viewfinder.
    func focus(atNormalized point: CGPoint) {
        guard let geometry = controller.hub.currentGeometry else { return }
        var x = point.x
        if mirrorsOutput { x = 1 - x }
        let scale = CGFloat(photoCrop.scale)
        x = 0.5 + (x - 0.5) / scale
        let y = 0.5 + (point.y - 0.5) / scale
        let frameX = (CGFloat(geometry.crop.x) + x * CGFloat(geometry.crop.width)) / geometry.source.width
        let frameY = (CGFloat(geometry.crop.y) + y * CGFloat(geometry.crop.height)) / geometry.source.height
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
        switch mode {
        case .photo:
            if countdown != nil {
                countdownTask?.cancel()
                countdown = nil
                return
            }
            guard phase == .idle, !isCapturing else { return }
            let seconds = settings.timer.seconds
            if seconds > 0 {
                startCountdown(seconds)
            } else {
                performCapture()
            }
        case .video:
            if phase == .videoRecording || phase == .reconfiguringLensInRecording {
                queuedPinch = nil
                queuedZoom = nil
                send(.stopRecordingTap)
            } else if phase == .idle {
                guard lookSource == source else { showNotice("Preparing filter…"); return }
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
        Task { await applyConfig() }
    }


    private func reconfigure() {
        let switchingLens = phase == .reconfiguringLens
        let started = Diagnostics.now
        if switchingLens {
            controller.hub.holdPreview()
            showsSwitchBlur = true
        }
        send(.reconfigurationSessionDidStart)
        Task {
            if phase == .reconfiguringMode, mode == .video { _ = await controller.requestMicrophoneAccess() }
            // Only blur when the switch is slow enough to notice.
            let blur = Task {
                try? await Task.sleep(for: .milliseconds(90))
                if !Task.isCancelled { showsSwitchBlur = true }
            }
            let info = await applyConfig()
            if switchingLens {
                // A front camera can switch the source from Apple Log to SDR.
                // Don't reveal the new feed through the old transfer function.
                let deadline = Diagnostics.now + 0.45
                while lookSource != source && Diagnostics.now < deadline && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(8))
                }
                if lookSource != source {
                    controller.hub.configure(look: .identity, logLook: nil,
                        aspect: mode == .photo ? settings.aspect : .ratio16x9,
                        mirror: mirrorsOutput, crossfade: false)
                }
            }
            if info.didReconfigure || switchingLens {
                Diagnostics.log("camera.configured front=\(lens == .front)", since: started)
                let fresh = await waitForFreshFrames()
                Diagnostics.log("camera.preview fresh=\(fresh)", since: started)
            }
            blur.cancel()
            showsSwitchBlur = false
            send(.reconfigurationSessionDidFinish)
            drainZoom()
        }
    }

    /// Keep the transition over the old image until a new preview is queued.
    private func waitForFreshFrames() async -> Bool {
        let start = controller.hub.prepareFreshPreview()
        let deadline = Diagnostics.now + 0.45
        while !Task.isCancelled && Diagnostics.now < deadline {
            if controller.hub.frameCount > start { return true }
            try? await Task.sleep(for: .milliseconds(8))
        }
        return false
    }

    /// Apple Log depends only on the setting, mode and camera, never on the preset, so switching presets
    /// never rebuilds the session.
    private var wantsAppleLog: Bool {
        settings.appleLogVideo && mode == .video && lens != .front
    }

    private func reapplyIfAppleLogChanged() {
        guard mode == .video, !isRecording, wantsAppleLog != appleLogRequested else { return }
        refreshConfiguration()
    }

    @discardableResult
    private func applyConfig() async -> CaptureSessionController.DeviceInfo {
        appleLogRequested = wantsAppleLog
        let separateCameras = settings.separateCameras
        if mode == .video, machine.configuration.format.fps > FormatChooser.highFrameRate,
           lens != .front, lens != .wide {
            _ = try? machine.handle(.updateZoomLens(.wide))
            digitalZoom = 1
        }
        let config = CaptureSessionController.Config(
            lens: machine.configuration.lens,
            mode: machine.configuration.mode,
            format: machine.configuration.format,
            stabilization: settings.videoStabilization,
            appleLog: appleLogRequested,
            appleLog2: settings.appleLog2,
            digitalZoom: usesBayerCrop ? 1 : digitalZoom,
            exposureBias: evBias,
            wantsRAW: settings.capturesRAW,
            rawFormat: settings.rawFormat,
            photoResolution: settings.photoResolution,
            motion: settings.autoMotion && machine.configuration.mode == .video,
            separateCameras: separateCameras,
            autoMacro: settings.autoMacro
        )
        let info = await controller.apply(config)
        activeVideoFormat = info.effectiveFormat ?? machine.configuration.format
        isSingleCamera = info.singleCamera
        recordingLenses = info.recordingLenses
        maximumDigitalZoom = info.maxDigitalZoom
        if let range = info.zoomRange { nativeZoomRange = range }
        focalLengths = info.focalLengths
        rawAvailable = info.rawAvailable
        appleLogActive = info.appleLogActive
        appleLog2Active = info.appleLog2Active
        if !info.frameRates.isEmpty { frameRates = info.frameRates }
        await settleRotation(deviceID: info.deviceID)
        syncExposure()
        // Apple Log asked for, but the selected camera/format cannot deliver it: say so once.
        if mode == .video, settings.appleLogVideo, !appleLogActive || (settings.appleLog2 && !appleLog2Active) {
            let actual = appleLogActive ? "Apple Log" : "graded SDR"
            let note = "\(settings.videoProfile.rawValue) is unavailable on this lens at \(Self.describe(activeVideoFormat)). Using \(actual)."
            if lastLogNote != note { showNotice(note) }
            lastLogNote = note
        } else {
            lastLogNote = nil
        }
        if mode == .video, config.format.fps != activeVideoFormat.fps, info.budgetFallback == nil {
            showNotice("This camera supports \(Self.describe(activeVideoFormat)).")
        }
        if let fallback = info.budgetFallback {
            let load = info.budgetCost.map { " (load \(String(format: "%.2f", $0)), the limit is 1)" } ?? ""
            message = "\(Self.describe(config.format)) is more than the camera can run here\(load), so \(Self.describe(fallback)) is used."
            onFormatFallback?(fallback)
        }
        refreshStops()
        if lookSource != source { onSourceChanged?() }
        updateHub()
        return info
    }

    /// "4K 120 fps".
    private static func describe(_ format: VideoFormat) -> String {
        return "\(format.width >= 3840 ? "4K" : "\(format.height)p") \(format.fps) fps"
    }

    /// Resolve orientation before unfreezing the preview. Some front formats
    /// are already portrait. Never rotate a second time on a delayed timer.
    private func settleRotation(deviceID: String?) async {
        guard let deviceID else { return }
        guard lens == .front, let device = AVCaptureDevice(uniqueID: deviceID) else {
            rotationAngle = 90
            return
        }
        let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        var angle = portraitAngles[deviceID] ?? 90
        if portraitAngles[deviceID] == nil, deviceOrientation == .portrait {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            angle = Self.quarterTurn(coordinator.videoRotationAngleForHorizonLevelCapture)
            portraitAngles[deviceID] = angle
        }
        let swapsAxes = angle == 90 || angle == 270
        if size.width != size.height && (size.width > size.height) != swapsAxes {
            angle = Self.quarterTurn(angle - 90)
        }
        rotationAngle = angle
        await controller.setPortraitAngle(angle, deviceID: deviceID)
    }

    /// 0, 90, 180 or 270.
    private static func quarterTurn(_ angle: CGFloat) -> CGFloat {
        let turns = Int((angle / 90).rounded()) % 4
        return CGFloat((turns + 4) % 4 * 90)
    }

    private func refreshStops() {
        if lens == .front {
            zoomStops = []
            zoomReading = ZoomStop.Reading(stop: nil, live: nil)
            return
        }
        zoomStops = mode == .photo
            ? ZoomStop.photoStops(focalLengths: focalLengths, digital: settings.digitalZoomStop)
            : ZoomStop.videoStops(focalLengths: focalLengths)
        zoomFactor = digitalZoom
        updateZoomReading()
    }

    // Bayer capture must use the physical sensor at native zoom. Digital zoom is
    // reversible framing metadata, applied to the preview and the developed image.
    private var usesBayerCrop: Bool {
        mode == .photo && settings.capturesRAW && settings.rawFormat == .bayer && lens != .front
    }

    var photoCrop: PhotoCrop {
        var crop = PhotoCrop()
        if usesBayerCrop { crop.scale = min(4, max(1, zoomFactor)) }
        return crop
    }

    private var mirrorsOutput: Bool { lens == .front && settings.mirrorFrontCamera }

    private func updateHub(crossfade: Bool = false) {
        guard lookSource == source else { return }
        let aspect: AspectOption? = mode == .photo ? settings.aspect : .ratio16x9
        controller.hub.configure(
            look: look,
            logLook: appleLogActive ? look : nil,
            aspect: aspect,
            mirror: mirrorsOutput,
            crossfade: crossfade
        )
        // 4K at 120 fps cannot be graded twice per frame, so the viewfinder runs at 30 while recording is whole.
        controller.hub.setPreviewRate(mode == .video && activeVideoFormat.fps > FormatChooser.highFrameRate ? 30 : 0)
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
        let shutterTime = Diagnostics.now
        let trace = "photo." + String(UUID().uuidString.prefix(8))
        Diagnostics.log("\(trace) shutter raw=\(settings.capturesRAW) format=\(settings.rawFormat)")
        isCapturing = true
        Haptics.impact(.medium)
        let mirror = mirrorsOutput
        let aspect = settings.aspect
        let heldAs = deviceOrientation
        let crop = photoCrop
        controller.capturePhoto(flash: settings.flash, wantsRAW: settings.capturesRAW, rawFormat: settings.rawFormat) { [weak self] outcome in
            Task { @MainActor in
                guard let self else { return }
                self.isCapturing = false
                Diagnostics.log("\(trace) capture flash=\(outcome.flashFired) proRAW=\(outcome.proRAW) raw_bytes=\(outcome.raw?.count ?? 0) processed_bytes=\(outcome.processed?.count ?? 0) error=\(outcome.error.map { ($0 as NSError).code } ?? 0)", since: shutterTime)
                if outcome.raw == nil, outcome.processed == nil {
                    self.message = outcome.error?.localizedDescription ?? "The photo could not be captured."
                    return
                }
                self.onPhoto?(PhotoResult(
                    trace: trace, shutterTime: shutterTime,
                    pendingDNG: outcome.pendingDNG, raw: outcome.raw,
                    processed: outcome.processed,
                    proRAW: outcome.proRAW, flashMeter: outcome.flashMeter,
                    crop: crop,
                    aspect: aspect,
                    mirror: mirror,
                    date: Date(),
                    orientation: heldAs
                ))
                if let note = outcome.rawNote { self.message = "RAW not saved: \(note)" }
            }
        }
    }

    // MARK: Video

    private func beginRecording() {
        Diagnostics.log("camera.beginRecording")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rec-\(UUID().uuidString).mov")
        recordingKeepsLog = appleLogActive && !settings.instantGrade
        recordingIsLog2 = recordingKeepsLog && appleLog2Active
        let bitrate = settings.videoBitrate
        controller.startRecording(url: url, lockExposure: settings.lockExposureWhileRecording, fps: activeVideoFormat.fps, quarterTurns: deviceOrientation.quarterTurns, keepsLog: recordingKeepsLog, bitrate: bitrate) { [weak self] in
            Task { @MainActor in self?.recordingDidStart() }
        } onFail: { [weak self] error in
            Task { @MainActor in self?.recordingDidFail(error) }
        }
    }

    private func recordingDidFail(_ error: Error) {
        Diagnostics.log("camera.recordingDidFail")
        controller.setRecordingLock(exposure: false)
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStart = nil
        message = error.localizedDescription
        send(.videoRecordingDidFinish)
    }

    private func recordingDidStart() {
        Diagnostics.log("camera.recordingDidStart")
        send(.videoRecordingDidStart)
        drainZoom()
        recordingSeconds = 0
        recordingStart = Date()
        recordingTimer?.invalidate()
        let timerInterval = 0.2
        recordingTimer = Timer.scheduledTimer(withTimeInterval: timerInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.recordingStart else { return }
                self.recordingSeconds = Date().timeIntervalSince(start)
            }
        }
    }

    private func endRecording() {
        Diagnostics.log("camera.endRecording")
        controller.setRecordingLock(exposure: false)
        controller.stopRecording { [weak self] url, error in
            Task { @MainActor in
                guard let self else { return }
                self.recordingTimer?.invalidate()
                self.recordingTimer = nil
                self.recordingStart = nil
                Diagnostics.log("video.finished success=\(url != nil)")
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
