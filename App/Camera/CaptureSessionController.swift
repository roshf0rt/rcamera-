import AVFoundation
import CameraCore
import UIKit

/// Everything that touches AVCaptureSession. Work runs on a private serial queue, so this class is
/// deliberately not main-actor isolated.
///
/// How switching stays fast, following Lampa and react-native-vision-camera:
/// - Formats are picked by hand (`.inputPriority`). Photos use a 4:3 stream about 1920 wide, and 1080p SDR
///   video reuses it cropped to 16:9, so photo ↔ video changes nothing in the session.
/// - The microphone lives in its own capture session. Adding audio to the camera session restarts it;
///   a separate session starts in the background without touching the viewfinder.
/// - The back cameras are one virtual device, so lens changes are zoom changes.
/// - The viewfinder and the recording have separate video outputs: the viewfinder stream is never
///   stabilized (stabilization buffers frames and makes the preview lag), the recording stream is.
final class CaptureSessionController: NSObject, @unchecked Sendable {
    struct Config: Sendable {
        var lens: LensID
        var mode: CaptureMode
        var format: VideoFormat
        var stabilization: VideoStabilization
        var appleLog: Bool
        /// Apple Log 2 instead of Apple Log where the format has it (iOS 26, iPhone 17 Pro).
        var appleLog2: Bool = false
        var digitalZoom: Double
        var exposureBias: Double
        var wantsRAW: Bool
        var rawFormat: RAWFormat
        var photoResolution: PhotoResolution
        /// AutoMotion runs in video: it sets shutter and ISO itself, which the combined back camera does not take.
        var motion: Bool = false
        /// The setting: every back lens runs as a camera of its own, never as the combined camera.
        var separateCameras: Bool = false
        /// The setting: the combined camera may switch to the ultra wide by itself for close subjects.
        var autoMacro: Bool = false
    }

    struct DeviceInfo: Sendable {
        var focalLengths: [LensID: Double]
        var rawAvailable: Bool
        var appleLogActive: Bool
        /// The Log that runs is Apple Log 2.
        var appleLog2Active = false
        /// The session was rebuilt, so the viewfinder paused for a moment.
        var didReconfigure: Bool
        /// Frame rates the camera runs for each video width (1920, 3840).
        var frameRates: [Int: [Int]] = [:]
        /// The camera in use, for `AVCaptureDevice(uniqueID:)`.
        var deviceID: String?
        /// The video format that runs instead of the one asked for, which was over the camera's hardware budget.
        var budgetFallback: VideoFormat?
        /// What the session's `hardwareCost` read when the format asked for was over budget (1 is the limit).
        var budgetCost: Double?
        /// A single back camera runs, not the combined one: lenses change by swapping cameras.
        var singleCamera = false
        var effectiveFormat: VideoFormat?
        var maxDigitalZoom = 30.0
        var supports48MP = false
        var zoomRange: ClosedRange<Double>?
        var supportsManualFocus = false
        var supports24MP = false
        var openGateFrameRates: [Int] = []
        var openGateLogFrameRates: [Int] = []
        var openGateLenses: Set<LensID> = []
        var configuredLens: LensID?
        var usesNativePreview = false
        var photoResolution: PhotoResolution = .mp12
        var whiteBalanceHeld = false
    }

    struct PhotoOutcome: @unchecked Sendable {
        var raw: Data?
        var processed: Data?
        var error: Error?
        /// Why no RAW came with the photo although it was asked for; nil when it did, or was not asked for.
        var rawNote: String?
        var deferredProxy: Data?
        var rawPixelCount: Int?
    }

    let session = AVCaptureSession()
    let hub: FrameHub
    #if RWATER
    let nativePreviewLayer: AVCaptureVideoPreviewLayer
    private var cameraInputs: [String: AVCaptureDeviceInput] = [:]
    #endif

    private let sessionQueue = DispatchQueue(label: "rcamera.session")
    private let captureQueue = DispatchQueue(label: "rcamera.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "rcamera.audio")
    private let photoOutput = AVCapturePhotoOutput()
    private let previewOutput = AVCaptureVideoDataOutput()
    private let recordOutput = AVCaptureVideoDataOutput()

    private let audioSession = AVCaptureSession()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var audioSettings: [String: Any]?

    private var videoInput: AVCaptureDeviceInput?
    private var outputsInstalled = false
    private var hasRecordOutput = false
    private var wantsSeparateRecordStream = true
    #if RWATER
    private var currentLogOpenGate = false
    private var currentProRAWRequested = false
    private var heldWhiteBalance: (deviceID: String, gains: AVCaptureDevice.WhiteBalanceGains)?
    @MainActor private var readinessCoordinator: AVCapturePhotoOutputReadinessCoordinator?
    @MainActor private var readinessDelegate: PhotoReadinessDelegate?
    #endif
    private var currentPosition: AVCaptureDevice.Position?
    /// True while the input is the physical wide camera for 120/240 fps video.
    private var currentHighFrameRate = false
    private var currentFormatIndex: Int?
    private var currentAppleLog = false
    /// What the last configuration asked for, and whether Apple Log 2 is what the device runs.
    private var currentAppleLog2Wanted = false
    private var activeAppleLog2 = false
    /// Cameras whose hand-picked 4:3 format gave no RAW. Their photos use the `.photo` preset instead,
    /// which always offers RAW where the camera has it, at the cost of a rebuild when switching to video.
    private var photoPresetDevices: Set<String> = []
    /// Zoom factor of the virtual device at which each lens takes over. 1 is the widest lens.
    private var lensZoomFactors: [LensID: Double] = [.wide: 1]
    private var photoDelegates: [Int64: PhotoCaptureDelegate] = [:]
    private var formatDescriptions: [String: [FormatDescriptor]] = [:]
    private let zoomLock = NSLock()
    private var pendingZoom: (lens: LensID, digital: Double, move: ZoomMove)?
    private var zoomScheduled = false

    /// One list the Camera Control button can scroll through, e.g. the presets.
    struct ControlPicker: @unchecked Sendable {
        var title: String
        var symbol: String
        var titles: [String]
        var selected: Int
        var pick: (Int) -> Void
    }

    /// What Camera Control offers besides zoom and exposure. Read on the session queue.
    private var controlPickers: [ControlPicker] = []
    /// The titles the installed pickers were built with; a change rebuilds them.
    private var installedPickerTitles: [[String]] = []
    private var installedControlsDevice: AVCaptureDevice?
    /// `AVCaptureIndexPicker`s by title, kept to move their selection when the app changes it.
    private var indexPickers: [String: AnyObject] = [:]
    private var controlsDelegate: AnyObject?
    /// The rotation that stands each camera's frames upright on the portrait screen, by device. 90 for the
    /// back cameras; front cameras are measured (`setPortraitAngle`), as some are mounted differently.
    private var portraitAngles: [String: CGFloat] = [:]

    private var portraitAngle: CGFloat {
        videoInput.flatMap { portraitAngles[$0.device.uniqueID] } ?? 90
    }

    override init() {
        hub = FrameHub(queue: captureQueue)
        #if RWATER
        nativePreviewLayer = AVCaptureVideoPreviewLayer(session: session)
        nativePreviewLayer.videoGravity = .resizeAspectFill
        #endif
        super.init()
    }

    // MARK: Permissions

    func requestVideoAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    // MARK: Session

    /// Brings the session in line with `config`. Safe to call repeatedly; the last call wins.
    func apply(_ config: Config) async -> DeviceInfo {
        #if RWATER
        // Keep the separate audio session warm across photo/video switches.
        setMicrophone(enabled: true)
        #else
        setMicrophone(enabled: config.mode == .video)
        #endif
        return await withCheckedContinuation { continuation in
            sessionQueue.async {
                continuation.resume(returning: self.applyOnQueue(config))
            }
        }
    }

    func stop() {
        setExposureMonitor(video: false, autoMotion: false, fps: 24)
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
        setMicrophone(enabled: false)
    }

    func prepareMicrophone() { setMicrophone(enabled: true) }

    private func backDevice() -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        for type in types {
            if let device = AVCaptureDevice.default(type, for: .video, position: .back) { return device }
        }
        return nil
    }

    private static func deviceType(for lens: LensID) -> AVCaptureDevice.DeviceType {
        switch lens {
        case .ultraWide: .builtInUltraWideCamera
        case .telephoto: .builtInTelephotoCamera
        default: .builtInWideAngleCamera
        }
    }

    /// `physicalLens` asks for that lens as a camera of its own, not as part of the combined back camera: Bayer RAW
    /// exists only on single cameras. The lenses then switch by swapping cameras, without the smooth zoom.
    private func device(for position: AVCaptureDevice.Position, highFrameRate: Bool = false, physicalLens: LensID? = nil) -> AVCaptureDevice? {
        if position == .front { return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) }
        #if !RWATER
        if highFrameRate, let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) { return wide }
        #endif
        if let physicalLens {
            let type = Self.deviceType(for: physicalLens)
            if let single = AVCaptureDevice.default(type, for: .video, position: .back) { return single }
        }
        return backDevice()
    }

    private struct FormatPlan {
        var index: Int?
        var appleLog: Bool
        /// Used only when no format matched.
        var fallbackPreset: AVCaptureSession.Preset
    }

    private func rawFallbackKey(for device: AVCaptureDevice) -> String {
        #if RWATER
        device.uniqueID
        #else
        String(device.position.rawValue)
        #endif
    }

    private func plan(for config: Config, device: AVCaptureDevice) -> FormatPlan {
        let formats = describedFormats(of: device)
        // 48 MP photos may need a format of their own; video keeps sharing the light 12 MP one.
        #if RWATER
        let photo = FormatChooser.underwaterPhotoFormat(formats, resolution: config.mode == .photo ? config.photoResolution : .mp12)
        if config.mode == .video, config.format.openGate,
           let openGate = FormatChooser.openGateFormat(formats, fps: config.format.fps, appleLog: config.appleLog) {
            return FormatPlan(index: openGate.index, appleLog: config.appleLog, fallbackPreset: .photo)
        }
        #else
        let photo = FormatChooser.photoFormat(formats, maxPixels: config.mode == .photo ? config.photoResolution.pixelLimit : FormatChooser.preferredPhotoPixels)
        #endif
        let fallback: AVCaptureSession.Preset = config.mode == .photo
            ? .photo
            : (config.format.width >= 3840 ? .hd4K3840x2160 : .hd1920x1080)
        if config.mode == .photo {
            #if RWATER
            let canUseRawFallback = config.wantsRAW && config.rawFormat == .bayer
            #else
            let canUseRawFallback = config.wantsRAW
            #endif
            let usePreset = canUseRawFallback && photoPresetDevices.contains(rawFallbackKey(for: device))
            return FormatPlan(index: usePreset ? nil : photo?.index, appleLog: false, fallbackPreset: fallback)
        }
        var choice = FormatChooser.videoFormat(
            formats,
            width: config.format.width,
            fps: config.format.fps,
            appleLog: config.appleLog && device.position == .back,
            photo: photo
        )
        #if RWATER
        // Prefer a format that really offers the chosen stabilization at this resolution/FPS.
        // Never sacrifice Apple Log just to make a stabilization toggle appear to work.
        if config.stabilization != .off {
            let mode: AVCaptureVideoStabilizationMode = config.stabilization == .cinematic ? .cinematic : .standard
            let stabilized = formats.filter { device.formats[$0.index].isVideoStabilizationModeSupported(mode) }
            let sharedPhoto = photo.flatMap { candidate in stabilized.contains(where: { $0.index == candidate.index }) ? candidate : nil }
            if let preferred = FormatChooser.videoFormat(stabilized, width: config.format.width, fps: config.format.fps,
                                                        appleLog: config.appleLog && device.position == .back, photo: sharedPhoto),
               preferred.appleLog || choice?.appleLog != true {
                choice = preferred
            }
        }
        #endif
        return FormatPlan(index: choice?.format.index, appleLog: choice?.appleLog ?? false, fallbackPreset: fallback)
    }

    static func describe(_ formats: [AVCaptureDevice.Format]) -> [FormatDescriptor] {
        formats.enumerated().map { index, format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let photoPixels = format.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }
            #if RWATER && compiler(>=6.2)
            let log2: Bool
            if #available(iOS 26.0, *) { log2 = format.supportedColorSpaces.contains(.appleLog2) }
            else { log2 = false }
            #else
            let log2 = false
            #endif
            #if RWATER
            // ProRes RAW and Bayer descriptors can expose preview proxies. Those proxies do not
            // establish availability of a native, full-resolution Log video data stream.
            let rawSubtypes: [FourCharCode] = [0x6170726E, 0x61707268, 0x62703136, 0x62747032] // aprn, aprh, bp16, btp2
            let dataOutput = !rawSubtypes.contains(subtype)
                && !format.unsupportedCaptureOutputClasses.contains { $0 == AVCaptureVideoDataOutput.self }
            #else
            let dataOutput = true
            #endif
            return FormatDescriptor(
                index: index,
                width: Int(dimensions.width),
                height: Int(dimensions.height),
                maxFPS: format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0,
                supportsAppleLog: format.supportedColorSpaces.contains(.appleLog) || log2,
                isFullRange8Bit: subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                maxPhotoPixels: photoPixels.max() ?? 0,
                frameRateRanges: format.videoSupportedFrameRateRanges.map { $0.minFrameRate ... $0.maxFrameRate },
                photoPixelCounts: photoPixels,
                supportsAppleLog2: log2,
                supportsVideoDataOutput: dataOutput
            )
        }
    }

    /// Device formats are immutable capabilities. Cache their Objective-C queries on the session queue.
    private func describedFormats(of device: AVCaptureDevice) -> [FormatDescriptor] {
        if let formats = formatDescriptions[device.uniqueID] { return formats }
        let formats = Self.describe(device.formats)
        formatDescriptions[device.uniqueID] = formats
        return formats
    }

    private func applyOnQueue(_ requested: Config) -> DeviceInfo {
        var config = requested
        let position: AVCaptureDevice.Position = config.lens == .front ? .front : .back
        #if RWATER
        config.wantsRAW = config.wantsRAW && config.mode == .photo
        let proRAWRequested = config.wantsRAW && config.rawFormat == .proRAW
        let combined = backDevice()
        let requestedOpenGate = config.mode == .video && config.format.openGate
        let rearLenses: [LensID] = [.wide, .ultraWide, .telephoto]
        let physicalFormats: [(LensID, [FormatDescriptor])] = position == .back && requestedOpenGate ? rearLenses.compactMap { lens in
            guard let camera = self.device(for: .back, physicalLens: lens),
                  !camera.isVirtualDevice, camera.deviceType == Self.deviceType(for: lens) else { return nil }
            return (lens, describedFormats(of: camera))
        } : []
        let gateLenses = Set(physicalFormats.compactMap { lens, formats in
            UnderwaterProfile.openGateRates(formats, appleLog: config.appleLog).isEmpty ? nil : lens
        })
        let combinedFormats = combined.flatMap { $0.isVirtualDevice ? describedFormats(of: $0) : nil } ?? []
        if position == .back, requestedOpenGate, !gateLenses.contains(config.lens),
           UnderwaterProfile.openGateRates(combinedFormats, appleLog: config.appleLog).isEmpty,
           let supported = rearLenses.first(where: { gateLenses.contains($0) }) {
            config.lens = supported
            config.digitalZoom = 1
        }
        #endif
        // The multi-camera virtual device offers no formats above 60 fps; the main camera alone does.
        let highFrameRate = config.mode == .video && config.format.fps > FormatChooser.highFrameRate && position == .back
        // 4K at 120 fps takes nearly all of the camera's budget: the photo output asks for as little as it can, and
        // the recording takes the viewfinder's own stream instead of a second one at full size.
        // Bayer RAW photos come from one camera at a time: the lens asked for, on its own. So does video with AutoMotion:
        // the combined back camera takes no custom exposure (Apple's documentation says so for the triple camera), so
        // shutter and ISO can only be set on a single camera.
        #if RWATER
        let needsPhysical = UnderwaterProfile.needsPhysicalCamera(
            mode: config.mode, format: config.format, appleLog: config.appleLog,
            photoResolution: config.photoResolution,
            virtualFormats: combinedFormats
        )
        let virtualGateAvailable = requestedOpenGate && !UnderwaterProfile.openGateRates(combinedFormats, appleLog: config.appleLog).isEmpty
        let physicalLogGate = requestedOpenGate && config.appleLog && gateLenses.contains(config.lens)
        let physicalRequired = physicalLogGate || (needsPhysical && !(virtualGateAvailable && !gateLenses.contains(config.lens)))
        #else
        let physicalRequired = false
        #endif
        let singleCamera = position == .back && (
            (config.mode == .photo && config.wantsRAW && config.rawFormat == .bayer)
                || (config.mode == .video && config.motion)
                // Separate cameras by choice.
                || config.separateCameras
                || physicalRequired
        )
        let wanted = self.device(for: position, highFrameRate: highFrameRate, physicalLens: singleCamera ? config.lens : nil)
        let needsInput = videoInput == nil || currentPosition != position || currentHighFrameRate != highFrameRate
            || (wanted != nil && videoInput?.device.uniqueID != wanted?.uniqueID)
        let candidate = needsInput ? wanted : videoInput?.device
        guard let device = candidate else {
            return DeviceInfo(focalLengths: ZoomStop.defaultFocalLengths, rawAvailable: false, appleLogActive: false, didReconfigure: false, frameRates: [:])
        }

        #if RWATER
        // Validate against the selected lens, never borrow another lens's frame rates.
        if config.mode == .video {
            let formats = describedFormats(of: device)
            let candidates = UnderwaterProfile.frameRateChoices
            if config.format.openGate {
                if let chosen = UnderwaterProfile.openGateChoice(formats, fps: config.format.fps, appleLog: config.appleLog) {
                    config.format = chosen
                    config.stabilization = .off
                } else {
                    config.format.openGate = false
                }
            }
            if !config.format.openGate {
                var rates = FormatChooser.frameRates(formats, width: config.format.width, candidates: candidates, appleLog: config.appleLog)
                if rates.isEmpty { rates = FormatChooser.frameRates(formats, width: config.format.width, candidates: candidates) }
                if rates.isEmpty {
                    config.format.width = 1920
                    config.format.height = 1080
                    rates = FormatChooser.frameRates(formats, width: 1920, candidates: candidates)
                }
                config.format.fps = UnderwaterProfile.supportedFPS(config.format.fps, available: rates)
            }
        }
        #endif
        let leanPhotoOutput = config.mode == .video && (config.format.fps > FormatChooser.highFrameRate || config.format.openGate)
        let formatPlan = self.plan(for: config, device: device)
        #if RWATER
        let logOpenGate = config.mode == .video && config.format.openGate && formatPlan.appleLog
        let separateStream = config.mode == .video && formatPlan.appleLog && !logOpenGate
            && config.format.fps <= FormatChooser.highFrameRate
        let usePhotoOutput = !formatPlan.appleLog
        #else
        let separateStream = !leanPhotoOutput
        #endif
        let needsFormat = needsInput
            || formatPlan.index != currentFormatIndex
            || formatPlan.appleLog != currentAppleLog
            || (formatPlan.appleLog && config.appleLog2 != currentAppleLog2Wanted)
            || (formatPlan.index == nil && session.sessionPreset != formatPlan.fallbackPreset)
        #if RWATER
        let structural = needsFormat || !outputsInstalled || wantsSeparateRecordStream != separateStream
            || currentLogOpenGate != logOpenGate || currentProRAWRequested != proRAWRequested
        #else
        let structural = needsFormat || !outputsInstalled
        #endif
        let wasRunning = session.isRunning

        if structural {
            // A new format brings its own exposure limits: the loop starts again from the camera's exposure.
            resetMotion()
            pictureLuma = nil
            clippedShare = nil
            highlightGuard = HighlightGuard()
            guardReadingTime = nil
            if needsInput { meterSign = nil }
            session.beginConfiguration()
            session.automaticallyConfiguresCaptureDeviceForWideColor = false
            installOutputsIfNeeded()
            #if RWATER
            if logOpenGate || currentLogOpenGate {
                // Release legacy pixel-format overrides before changing the device's active format.
                previewOutput.videoSettings = [:]
                recordOutput.videoSettings = [:]
            }
            if !usePhotoOutput, session.outputs.contains(photoOutput) { session.removeOutput(photoOutput) }
            if formatPlan.appleLog { configureNativePreview(enabled: false) }
            #endif
            setRecordStream(separate: separateStream)
            wantsSeparateRecordStream = separateStream
            if needsInput {
                swapInput(to: device, position: position)
                currentHighFrameRate = highFrameRate
            }
            if let index = formatPlan.index, index < device.formats.count {
                setFormat(device.formats[index], appleLog: formatPlan.appleLog, log2: config.appleLog2, on: device)
            } else if session.canSetSessionPreset(formatPlan.fallbackPreset) {
                session.sessionPreset = formatPlan.fallbackPreset
                setColorSpace(appleLog: false, on: device)
                activeAppleLog2 = false
            }
            currentFormatIndex = formatPlan.index
            currentAppleLog = formatPlan.appleLog
            currentAppleLog2Wanted = config.appleLog2
            #if RWATER
            currentLogOpenGate = logOpenGate
            currentProRAWRequested = proRAWRequested
            if usePhotoOutput, !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
                session.addOutput(photoOutput)
            }
            if session.outputs.contains(photoOutput) {
                configurePhotoOutput(device: device, resolution: config.photoResolution, rawFormat: config.rawFormat, wantsRAW: config.wantsRAW, lean: leanPhotoOutput)
            }
            #else
            configurePhotoOutput(device: device, resolution: config.photoResolution, rawFormat: config.rawFormat, wantsRAW: config.wantsRAW, lean: leanPhotoOutput)
            #endif
            #if !RWATER
            if #available(iOS 18.0, *) { installControls(device: device) }
            #endif
            #if RWATER
            configureSingleCameraFocus(device)
            #else
            if config.separateCameras { configureSingleCameraFocus(device) }
            #endif
            session.commitConfiguration()
            // 10-bit Y'CbCr keeps Apple Log precise. The list of pixel formats is only valid after the commit.
            #if RWATER
            let nativeSize = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let nativeVideo = config.mode == .video && Int(nativeSize.width) * 9 == Int(nativeSize.height) * 16
            setPixelFormat(tenBit: formatPlan.appleLog, nativeSDRRecording: position == .back && (config.format.openGate || nativeVideo),
                prefer420: logOpenGate)
            configureNativePreview(enabled: !formatPlan.appleLog)
            #else
            setPixelFormat(tenBit: formatPlan.appleLog)
            #endif

            // A configuration over the camera's hardware budget stalls or stops the session; as Kino does,
            // step down to the next lighter format and say which one runs.
            let cost = Double(session.hardwareCost)
            #if RWATER
            let lighter = lighterFormat(than: config.format, on: device, appleLog: config.appleLog)
            #else
            let lighter = FormatChooser.lighter(than: config.format)
            #endif
            if config.mode == .video, cost > 1, let lighter {
                var next = config
                next.format = lighter
                var info = applyOnQueue(next)
                info.budgetFallback = info.budgetFallback ?? lighter
                info.budgetCost = info.budgetCost ?? cost
                return info
            }
        }

        // A new photo size does not need a new format, so it is applied on every configuration.
        if !structural, session.outputs.contains(photoOutput) {
            configurePhotoOutput(device: device, resolution: config.photoResolution, rawFormat: config.rawFormat, wantsRAW: config.wantsRAW, lean: leanPhotoOutput)
        }

        // RAW is what Redevelop works from. If the chosen format has none, fall back to the photo preset once.
        let rawKey = rawFallbackKey(for: device)
        #if RWATER
        let rawMissing = config.mode == .photo && config.rawFormat == .bayer
            && !photoOutput.availableRawPhotoPixelFormatTypes.contains(where: AVCapturePhotoOutput.isBayerRAWPixelFormat)
        #else
        let rawMissing = photoOutput.availableRawPhotoPixelFormatTypes.isEmpty
        #endif
        if structural, config.mode == .photo, config.wantsRAW, position == .back, formatPlan.index != nil,
           rawMissing, !photoPresetDevices.contains(rawKey) {
            photoPresetDevices.insert(rawKey)
            return applyOnQueue(config)
        }

        // Queued frames of a 4K 120 fps recording would fill memory; past 60 fps late frames are dropped
        // (the recorder repeats the previous one).
        #if RWATER
        if hasRecordOutput, !recordOutput.alwaysDiscardsLateVideoFrames { recordOutput.alwaysDiscardsLateVideoFrames = true }
        #else
        if hasRecordOutput { recordOutput.alwaysDiscardsLateVideoFrames = config.format.fps > FormatChooser.highFrameRate }
        #endif
        configureDevice(config, device: device, rampZoom: !structural)
        applyMacroBehavior(autoMacro: config.autoMacro, on: device)
        #if RWATER
        if config.mode != .video || heldWhiteBalance?.deviceID != device.uniqueID { heldWhiteBalance = nil }
        let whiteBalanceHeld = heldWhiteBalance != nil
        #else
        let whiteBalanceHeld = false
        #endif
        applyWhiteBalance(on: device)
        configureConnections(config)

        if !session.isRunning { session.startRunning() }

        // Rates come from the camera in use and, on the back, from the main camera alone, which is where
        // 120 and 240 fps live.
        var described = describedFormats(of: device)
        #if RWATER
        // A virtual camera may lack high-FPS or 48 MP formats available on its selected physical lens.
        let physical = position == .back ? self.device(for: position, physicalLens: config.lens) : nil
        if device.isVirtualDevice, let physical { described += describedFormats(of: physical) }
        #endif
        #if !RWATER
        if position == .back, let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back), wide != device {
            described += describedFormats(of: wide)
        }
        #endif
        #if RWATER
        let candidates = UnderwaterProfile.frameRateChoices
        #else
        let candidates = [24, 30, 60, 120, 240]
        #endif
        let focals = focalLengths()
        #if RWATER
        let lensFactor = ZoomStop(lens: config.lens, label: "").factor(focalLengths: focals, normalize: false)
        #else
        let lensFactor = ZoomStop(lens: config.lens, label: "").factor(focalLengths: focals)
        #endif
        let zoomScale = device.isVirtualDevice ? 1 / (lensZoomFactors[.wide] ?? 1) : (position == .front ? 1 : lensFactor)
        let minZoom = Double(device.minAvailableVideoZoomFactor) * zoomScale
        let maxZoom = Double(min(device.maxAvailableVideoZoomFactor, 30)) * zoomScale
        #if RWATER
        let supportsManualFocus = (physical ?? device).isLockingFocusWithCustomLensPositionSupported
        let supports24MP = described.contains { $0.photoPixelCounts.contains(PhotoResolution.mp24.pixelLimit ?? 0) }
        let gateFormats = position == .back ? described + combinedFormats + physicalFormats.flatMap { $0.1 } : described
        let openGateRates = UnderwaterProfile.openGateRates(gateFormats, appleLog: false)
        let openGateLogRates = UnderwaterProfile.openGateRates(gateFormats, appleLog: true)
        let recordSettings = (hasRecordOutput ? recordOutput : previewOutput).videoSettings
        let recordPixelFormat = (recordSettings?[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
        let nativeLog = device.activeColorSpace == .appleLog || activeAppleLog2
        // The native output dictionary can omit its pixel format until frames arrive. For Open
        // Gate, CameraEngine verifies the full-size 10-bit Log frame before arming the shutter.
        let keepsLog = nativeLog && (logOpenGate || recordPixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || recordPixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
        let usesNativePreview = !formatPlan.appleLog
        let dimensions = photoOutput.maxPhotoDimensions
        let pixels = Int(dimensions.width) * Int(dimensions.height)
        let photoResolution: PhotoResolution = pixels >= 30_000_000 ? .mp48
            : (photoOutput.isAutoDeferredPhotoDeliveryEnabled ? .mp24 : .mp12)
        let rawAvailable = session.outputs.contains(photoOutput)
            && photoOutput.availableRawPhotoPixelFormatTypes.contains { type in
                config.rawFormat == .proRAW ? AVCapturePhotoOutput.isAppleProRAWPixelFormat(type)
                    : AVCapturePhotoOutput.isBayerRAWPixelFormat(type)
            }
        #else
        let supportsManualFocus = device.isLockingFocusWithCustomLensPositionSupported
        let supports24MP = false
        let openGateRates: [Int] = []
        let openGateLogRates: [Int] = []
        let gateLenses: Set<LensID> = []
        let keepsLog = formatPlan.appleLog
        let usesNativePreview = false
        let photoResolution: PhotoResolution = .mp12
        let rawAvailable = session.outputs.contains(photoOutput) && !photoOutput.availableRawPhotoPixelFormatTypes.isEmpty
        #endif
        return DeviceInfo(
            focalLengths: focals,
            rawAvailable: rawAvailable,
            appleLogActive: keepsLog,
            appleLog2Active: keepsLog && activeAppleLog2,
            didReconfigure: structural && wasRunning,
            frameRates: [1920: FormatChooser.frameRates(described, width: 1920, candidates: candidates), 3840: FormatChooser.frameRates(described, width: 3840, candidates: candidates)],
            deviceID: device.uniqueID,
            singleCamera: position == .back && !device.isVirtualDevice,
            effectiveFormat: config.mode == .video ? config.format : nil,
            maxDigitalZoom: Double(device.maxAvailableVideoZoomFactor),
            supports48MP: described.contains { $0.maxPhotoPixels > 30_000_000 },
            zoomRange: minZoom ... max(minZoom, maxZoom),
            supportsManualFocus: supportsManualFocus,
            supports24MP: supports24MP,
            openGateFrameRates: openGateRates,
            openGateLogFrameRates: openGateLogRates,
            openGateLenses: gateLenses,
            configuredLens: config.lens,
            usesNativePreview: usesNativePreview,
            photoResolution: photoResolution,
            whiteBalanceHeld: whiteBalanceHeld
        )
    }

    #if RWATER
    private func lighterFormat(than format: VideoFormat, on device: AVCaptureDevice, appleLog: Bool) -> VideoFormat? {
        let formats = describedFormats(of: device)
        let candidates = UnderwaterProfile.frameRateChoices
        let rates = format.openGate
            ? UnderwaterProfile.openGateRates(formats, appleLog: appleLog)
            : FormatChooser.frameRates(formats, width: format.width, candidates: candidates, appleLog: appleLog)
        if let lower = rates.last(where: { $0 < format.fps }) {
            return VideoFormat(width: format.width, height: format.height, fps: lower, openGate: format.openGate)
        }
        return !format.openGate && format.width > 1920 ? .hd1080p30 : nil
    }
    #endif

    /// Sets how far a camera's frames are turned, and turns them at once when it is the camera in use.
    func setPortraitAngle(_ angle: CGFloat, deviceID: String) {
        sessionQueue.async {
            guard self.portraitAngles[deviceID] != angle else { return }
            self.portraitAngles[deviceID] = angle
            guard self.videoInput?.device.uniqueID == deviceID else { return }
            for connection in [self.previewOutput, self.recordOutput, self.photoOutput].compactMap({ $0.connection(with: .video) }) {
                self.rotate(connection)
            }
            #if RWATER
            self.configureNativePreview(enabled: !self.currentAppleLog)
            #endif
        }
    }

    private func rotate(_ connection: AVCaptureConnection) {
        let angle = portraitAngle
        if connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle { connection.videoRotationAngle = angle }
        // Mirroring is the grader's job, so the connection never mirrors.
        if connection.isVideoMirroringSupported, connection.isVideoMirrored {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
    }

    #if RWATER
    private func configureNativePreview(enabled: Bool) {
        guard let connection = nativePreviewLayer.connection else { return }
        let angle = portraitAngle
        if connection.isVideoRotationAngleSupported(angle), connection.videoRotationAngle != angle {
            connection.videoRotationAngle = angle
        }
        if connection.isEnabled != enabled { connection.isEnabled = enabled }
    }
    #endif

    // MARK: Exposure readout and AutoMotion

    private var meterTimer: DispatchSourceTimer?
    private var meterInterval = 0
    private var motionEnabled = false
    /// Who runs exposure while AutoMotion is on: the loop, or the camera when the light is out of reach.
    private var motionMode: MotionExposure.Mode = .native
    /// Passed back to `MotionExposure.step`.
    private var motionStrikes = 0
    /// Stops to the right of the camera's target that Apple Log is exposed at (ETTR); 0 outside Log.
    private var ettrTarget = 0.0
    private var motionPolicy = MotionExposure.Policy.classic
    /// Takes the ETTR bias back while the Log picture clips (`HighlightGuard`).
    private var highlightGuard = HighlightGuard()
    /// The latest share of clipped Log highlights, and when it came; older than a second counts as unmeasured.
    private var clippedShare: (share: Double, at: Date)?
    private var guardReadingTime: Date?
    /// Which way the camera's meter reads (`MotionExposure.Meter`): +1 or -1 once found out, 0 when it did
    /// not answer, nil before the test. Kept for the session: it is a property of the device.
    private var meterSign: Double?
    /// The test change in flight: the offset before it, its size in stops, and the steps waited since.
    private var meterProbe: (before: Double, stops: Double, steps: Int)?
    /// A meter that did not answer is tried again after this time.
    private var meterRetryAt = Date.distantPast
    /// Catches a meter read the wrong way while the loop runs (see `MeterWatch`).
    private var meterWatch = MeterWatch()
    /// The ETTR bias the manual loop used last; nil while the meter is being tested or native AE runs.
    private var ettrInForce: Double?
    /// How fast the held-shutter loop is moving the exposure (stops per second), and when it last stepped.
    private var motionVelocity = 0.0
    /// The last shutter and ISO the loop asked for.
    private var lastCommanded: CineExposure.Setting?
    private var lastMotionStep = Date.distantPast
    /// The viewfinder picture's mean brightness and when it was read (FrameHub).
    private var pictureLuma: (value: Double, at: Date)?
    private var videoFPS = 24
    private var userLocked = false
    /// Explicit user override only. Nil is continuous autofocus; neither setting disables LiDAR hardware.
    private var manualFocusPosition: Float?
    /// Exposure and white balance held where they were when the recording started.
    private var recordingExposureLock = false
    private var recordingWhiteBalanceLock = false
    /// White balance held at a colour temperature and tint; nil lets the camera pick it.
    private var manualWhiteBalance: (kelvin: Int, tint: Int)?

    /// What the video viewfinder shows: shutter, shutter angle and ISO as the camera runs them, and with
    /// AutoMotion on, how they stand against the 180° rule.
    struct CineState: Equatable, Sendable {
        var shutter: String
        var angle: Int
        var iso: Int
        /// Nil while AutoMotion is off.
        var status: MotionExposure.Status?
        /// What the loop sees, for the line over the bar: the meter, the ISO range, the way the meter reads.
        var detail: String = ""
        /// The push to the right in force for Log (stops) and the one wanted; nil without ETTR.
        var ettr: Double?
        var ettrTarget: Double?
    }

    /// Called on the main queue with the readout, or nil when it stops (outside video).
    var onCineState: (@Sendable (CineState?) -> Void)?
    /// Mains frequency where the phone is, for flicker-free shutter times.
    /// No flicker-safe timing: AutoMotion holds the exact 180° rule, as the room is lit for it.
    private let mainsHz: Int? = nil
    private var lastCineState: CineState?
    private var lastReport = Date.distantPast
    private var meterDetail = ""
    /// The shutter cap of `cappedStep` is in force, and whether it has been lifted to the frame time.
    private var capHeld = false
    private var capLifted = false

    /// Reads exposure in video and runs RWater's per-frame ISO glide while AutoMotion is on.
    /// `ettr` is the Apple Log push; zero outside Log. The readout alone runs eight times a second.
    func setExposureMonitor(video: Bool, autoMotion: Bool, fps: Int, holdsShutter: Bool = true, ettr: Double = 0) {
        sessionQueue.async {
            let policyChanged = self.motionPolicy != (holdsShutter ? .holdShutter : .classic)
            self.motionPolicy = holdsShutter ? .holdShutter : .classic
            let target = video && autoMotion && holdsShutter ? min(max(ettr, 0), 1.5) : 0
            if self.ettrTarget != target {
                self.ettrTarget = target
                self.highlightGuard = HighlightGuard(bias: 0)
                self.guardReadingTime = nil
                self.clippedShare = nil
                if target == 0 { self.ettrInForce = nil }
            }
            if target > 0 {
                self.hub.setHighlightHandler { [weak self] share in
                    self?.sessionQueue.async { self?.clippedShare = (share, Date()) }
                }
            } else {
                self.hub.setHighlightHandler(nil)
                self.clippedShare = nil
            }
            if video && autoMotion {
                self.hub.setBrightnessHandler { [weak self] luma in
                    self?.sessionQueue.async { self?.pictureLuma = (luma, Date()) }
                }
            } else {
                self.hub.setBrightnessHandler(nil)
                self.pictureLuma = nil
            }
            let fpsChanged = self.videoFPS != fps
            self.videoFPS = fps
            let wasOn = self.motionEnabled
            self.motionEnabled = video && autoMotion
            // A new frame rate or a new switch-on starts the loop from the camera's own exposure again.
            if !self.motionEnabled || !wasOn || fpsChanged || policyChanged {
                self.resetMotion()
            }
            // Holding the shutter, the loop turns the ISO every frame, in small steps; the classic loop ten times a second.
            let interval = self.motionEnabled ? (holdsShutter ? max(16, 1000 / max(fps, 1)) : max(33, 3000 / max(fps, 1))) : 120
            if video, self.meterTimer == nil || self.meterInterval != interval {
                self.meterTimer?.cancel()
                let timer = DispatchSource.makeTimerSource(queue: self.sessionQueue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(interval))
                timer.setEventHandler { [weak self] in self?.meterTick() }
                self.meterTimer = timer
                self.meterInterval = interval
                timer.resume()
            } else if !video, let timer = self.meterTimer {
                timer.cancel()
                self.meterTimer = nil
                self.lastCineState = nil
                let report = self.onCineState
                DispatchQueue.main.async { report?(nil) }
            }
            // Leaving AutoMotion hands exposure back to the camera, and video HDR with it.
            if wasOn, !self.motionEnabled, !self.userLocked, !self.recordingExposureLock, let device = self.videoInput?.device,
               device.isExposureModeSupported(.continuousAutoExposure) {
                guard (try? device.lockForConfiguration()) != nil else { return }
                if device.activeFormat.isVideoHDRSupported { device.automaticallyAdjustsVideoHDREnabled = true }
                self.releaseCap(on: device)
                device.exposureMode = .continuousAutoExposure
                device.unlockForConfiguration()
            }
        }
    }

    /// Old ISO commands and ramp speed must not survive a new device, format or switch-on.
    /// Called only on the session queue.
    private func resetMotion() {
        motionMode = .native
        motionStrikes = 0
        resetGlide()
        meterProbe = nil
        ettrInForce = nil
    }

    /// Resume from the exposure actually held by a lock, with no accumulated ramp speed.
    private func resetGlide() {
        motionVelocity = 0
        lastCommanded = nil
        lastMotionStep = Date()
        meterWatch.reset()
    }

    private func meterTick() {
        guard let device = videoInput?.device else { return }
        let current = CineExposure.Setting(iso: Double(device.iso), duration: device.exposureDuration.seconds)
        guard current.duration > 0, current.iso > 0 else { return }
        var status: MotionExposure.Status?
        if motionEnabled {
            if !userLocked, !recordingExposureLock, device.isExposureModeSupported(.custom) {
                status = motionStep(device: device, current: current)
            } else {
                status = lastCineState?.status
                if userLocked {
                    meterDetail = "held: AE lock"
                } else if recordingExposureLock {
                    meterDetail = "held: recording"
                } else {
                    // The camera takes no manual exposure here: its auto exposure is held to the 180° time instead.
                    resetMotion()
                    if releaseVideoHDR(on: device) {
                        meterDetail = "video HDR off"
                    } else {
                        status = cappedStep(device: device, current: current)
                    }
                }
            }
        }
        let state = CineState(
            shutter: CineExposure.shutterText(current.duration),
            angle: CineExposure.shutterAngle(duration: current.duration, fps: videoFPS),
            iso: Int(current.iso.rounded()),
            status: status,
            detail: motionEnabled ? meterDetail : "loop is off",
            ettr: motionEnabled && ettrTarget > 0 ? ettrInForce : nil,
            ettrTarget: motionEnabled && ettrTarget > 0 ? ettrTarget : nil
        )
        // A new light is reported at once, numbers at most 8 times a second.
        let statusChanged = state.status != lastCineState?.status
        guard state != lastCineState, statusChanged || Date().timeIntervalSince(lastReport) > 0.12 else { return }
        lastCineState = state
        lastReport = Date()
        let report = onCineState
        DispatchQueue.main.async { report?(state) }
    }

    /// AutoMotion where the camera takes no manual exposure: auto exposure runs, and the longest shutter it may
    /// use is capped at the 180° time, so ISO makes up the rest. Bright light still makes it go shorter (ND),
    /// and where the ISO runs out the cap lifts to the frame time (LOW LIGHT), as the loop does with a manual shutter.
    private func cappedStep(device: AVCaptureDevice, current: CineExposure.Setting) -> MotionExposure.Status {
        let format = device.activeFormat
        let limits = CineExposure.Limits(
            minISO: Double(format.minISO),
            maxISO: Double(format.maxISO),
            minDuration: format.minExposureDuration.seconds,
            maxDuration: format.maxExposureDuration.seconds
        )
        let longest = min(limits.maxDuration, 1 / Double(max(videoFPS, 1)))
        let reference = min(max(CineExposure.referenceShutter(fps: videoFPS, mainsHz: mainsHz), limits.minDuration), longest)
        if current.iso >= limits.maxISO * 0.9 { capLifted = true } else if current.iso < limits.maxISO * 0.6 { capLifted = false }
        let cap = capLifted ? longest : reference
        if (try? device.lockForConfiguration()) != nil {
            if abs(device.activeMaxExposureDuration.seconds - cap) / cap > 0.01 {
                device.activeMaxExposureDuration = CMTime(seconds: cap, preferredTimescale: 1_000_000)
            }
            if device.exposureMode != .continuousAutoExposure, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
            capHeld = true
        }
        meterDetail = String(format: "auto, shutter cap 1/%d · ISO %d–%d", Int((1 / cap).rounded()), Int(limits.minISO), Int(limits.maxISO))
        let ratio = current.duration / reference
        if ratio > 1.15 { return .bent(stops: log2(reference / current.duration)) }
        if ratio >= 0.85 { return .cinematic }
        // A shorter shutter at an ISO well above the lowest is the camera's own choice, not bright light: it is its
        // auto exposure that splits the light, and here it cannot be told to do otherwise. Say so, not ND.
        if current.iso > limits.minISO * 3 { return .handedOver(tooBright: false) }
        if ratio >= 0.7 { return .settling }
        return .bent(stops: log2(reference / current.duration))
    }

    /// Lifts the shutter cap of `cappedStep`. The device is locked for configuration by the caller.
    private func releaseCap(on device: AVCaptureDevice) {
        guard capHeld else { return }
        device.activeMaxExposureDuration = device.activeFormat.maxExposureDuration
        capHeld = false
        capLifted = false
    }

    /// Video HDR (Dolby Vision) keeps the camera from taking a manual shutter and ISO, which AutoMotion needs;
    /// it is turned off while the loop runs. True when it was on and has just been turned off.
    private func releaseVideoHDR(on device: AVCaptureDevice) -> Bool {
        guard device.activeFormat.isVideoHDRSupported, device.automaticallyAdjustsVideoHDREnabled || device.isVideoHDREnabled,
              (try? device.lockForConfiguration()) != nil else { return false }
        defer { device.unlockForConfiguration() }
        device.automaticallyAdjustsVideoHDREnabled = false
        device.isVideoHDREnabled = false
        return true
    }

    /// One step of AutoMotion: sets the next shutter and ISO, or hands exposure to the camera.
    private func motionStep(device: AVCaptureDevice, current: CineExposure.Setting) -> MotionExposure.Status {
        let format = device.activeFormat
        let limits = CineExposure.Limits(
            minISO: Double(format.minISO),
            maxISO: Double(format.maxISO),
            minDuration: format.minExposureDuration.seconds,
            maxDuration: format.maxExposureDuration.seconds
        )
        // The camera's meter: in custom exposure it still reports how far the picture is from its target,
        // with the EV wheel's bias added, as Kino's AutoMotion reads it.
        let raw = min(max(Double(device.exposureTargetOffset), -4), 4)
        let offset = raw.isFinite ? raw : 0
        guard (try? device.lockForConfiguration()) != nil else {
            meterDetail = "device busy"
            return lastCineState?.status ?? .settling
        }
        defer { device.unlockForConfiguration() }
        releaseCap(on: device)

        // Which way the meter reads is found out first, by changing the exposure a little and watching it.
        guard let sign = meterSign else {
            ettrInForce = nil
            return testMeter(device: device, current: current, offset: offset, limits: limits)
        }
        if sign == 0 {
            ettrInForce = nil
            // The meter did not answer: the camera's own exposure runs, and the test is tried again later.
            if device.exposureMode != .continuousAutoExposure, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if Date() > meterRetryAt { meterSign = nil }
            meterDetail = String(format: "no meter %+.2f", raw)
            return .noMeter
        }
        // ETTR for Log: the guard follows the latest clipping reading, a fresh one or none.
        // Each reading moves the guard once; with none for a second the plain target applies.
        var bias = 0.0
        if ettrTarget > 0 {
            if let reading = clippedShare, Date().timeIntervalSince(reading.at) < 1 {
                if reading.at != guardReadingTime {
                    guardReadingTime = reading.at
                    highlightGuard.update(target: ettrTarget, clippedShare: reading.share)
                }
            } else {
                highlightGuard.update(target: ettrTarget, clippedShare: nil)
            }
            bias = min(highlightGuard.bias, ettrTarget)
        }
        // A loop on a meter read the wrong way drives the picture to black while the meter says too bright (or to
        // white while it says too dark). The picture itself tells: then the camera's exposure takes over and the
        // meter is tested again. A dark scene that is simply dark reads dark on both and is left alone.
        let luma = pictureLuma.flatMap { Date().timeIntervalSince($0.at) < 1 ? $0.value : nil }
        if motionMode == .motion, meterWatch.check(offset: offset * sign, pictureLuma: luma) {
            meterSign = nil
            resetMotion()
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            meterDetail = "meter read the wrong way: testing again"
            return .settling
        }
        if motionMode != .motion { meterWatch.reset() }
        ettrInForce = bias
        meterDetail = String(format: "meter %+.2f · ISO %d–%d · %@", offset * sign, Int(limits.minISO), Int(limits.maxISO), sign > 0 ? "+" : "−")
        if ettrTarget > 0 { meterDetail += String(format: " · ETTR %+.1f", bias) }
        // Stepping every frame, the camera's reading lags the last setting by a frame or two; the held-shutter loop
        // builds on what it last asked for, so no step is lost or taken twice.
        var base = current
        if motionPolicy == .holdShutter, motionMode == .motion, let asked = lastCommanded,
           abs(log2(asked.iso * asked.duration / (current.iso * current.duration))) < 0.5 {
            base = asked
        }
        let decision = MotionExposure.step(
            mode: motionMode,
            current: base,
            offset: offset * sign,
            fps: videoFPS,
            limits: limits,
            mainsHz: mainsHz,
            strikes: motionStrikes,
            policy: motionPolicy,
            bias: bias,
            velocity: motionMode == .motion ? motionVelocity : 0,
            interval: min(Date().timeIntervalSince(lastMotionStep), 0.25)
        )
        lastMotionStep = Date()
        motionMode = decision.mode
        motionStrikes = decision.strikes
        motionVelocity = decision.velocity
        if decision.mode != .motion { lastCommanded = nil }
        if let next = decision.setting {
            // Small steps every frame must all reach the camera, or slow changes would never add up.
            let threshold = motionPolicy == .holdShutter ? 0.0005 : 0.01
            let changed = abs(next.iso - current.iso) / current.iso > threshold || abs(next.duration - current.duration) / current.duration > threshold
            lastCommanded = next
            if changed || device.exposureMode != .custom {
                device.setExposureModeCustom(
                    duration: CMTime(seconds: next.duration, preferredTimescale: 1_000_000),
                    iso: Float(min(max(next.iso, limits.minISO), limits.maxISO)),
                    completionHandler: nil
                )
            }
        } else if device.exposureMode != .continuousAutoExposure, device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        return decision.status
    }

    /// The test of the meter (`MotionExposure.Meter`): one change of exposure, a few steps of waiting, one reading.
    /// Runs with the device locked for configuration by the caller.
    private func testMeter(device: AVCaptureDevice, current: CineExposure.Setting, offset: Double, limits: CineExposure.Limits) -> MotionExposure.Status {
        guard var probe = meterProbe else {
            guard let change = MotionExposure.Meter.probe(current: current, limits: limits) else {
                meterSign = 0
                meterRetryAt = Date().addingTimeInterval(10)
                return .noMeter
            }
            meterProbe = (before: offset, stops: change.stops, steps: 0)
            meterDetail = "testing the meter"
            device.setExposureModeCustom(
                duration: CMTime(seconds: change.setting.duration, preferredTimescale: 1_000_000),
                iso: Float(change.setting.iso),
                completionHandler: nil
            )
            return .settling
        }
        probe.steps += 1
        meterProbe = probe
        meterDetail = String(format: "testing the meter %+.2f → %+.2f", probe.before, offset)
        guard probe.steps >= MotionExposure.Meter.settleSteps else { return .settling }
        let sign = MotionExposure.Meter.sign(before: probe.before, after: offset, stops: probe.stops)
        meterProbe = nil
        meterSign = sign
        if sign == 0 { meterRetryAt = Date().addingTimeInterval(10) }
        // Back to the camera's own exposure: the loop takes it from there once the light has stood within reach.
        motionMode = .native
        motionStrikes = 0
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        return .settling
    }

    /// While recording, holds exposure and white balance where they were when it started. Both false
    /// releases them: AutoMotion picks up again, or the camera's own auto exposure and white balance.
    func setRecordingLocks(exposure: Bool, whiteBalance: Bool) {
        sessionQueue.async {
            let hadExposure = self.recordingExposureLock
            let hadWhiteBalance = self.recordingWhiteBalanceLock
            self.recordingExposureLock = exposure
            self.recordingWhiteBalanceLock = whiteBalance
            if hadExposure, !exposure { self.resetGlide() }
            guard let device = self.videoInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            // AutoMotion on its own shutter and ISO is held just by stopping the loop.
            let loopRuns = self.motionEnabled && self.motionMode == .motion
            if exposure, !hadExposure, !loopRuns, device.isExposureModeSupported(.locked) {
                device.exposureMode = .locked
            } else if !exposure, hadExposure, !self.userLocked, !loopRuns, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            #if RWATER
            if self.heldWhiteBalance != nil { return }
            #endif
            if self.manualWhiteBalance == nil {
                if whiteBalance, !hadWhiteBalance, device.isWhiteBalanceModeSupported(.locked) {
                    device.whiteBalanceMode = .locked
                } else if !whiteBalance, hadWhiteBalance, device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            }
        }
    }

    #if RWATER
    func toggleWhiteBalanceHold(completion: @escaping @Sendable (Bool?) -> Void) {
        sessionQueue.async {
            guard let device = self.videoInput?.device, self.session.isRunning,
                  device.isWhiteBalanceModeSupported(.locked),
                  device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance),
                  (try? device.lockForConfiguration()) != nil else {
                completion(nil)
                return
            }
            defer { device.unlockForConfiguration() }
            if self.heldWhiteBalance?.deviceID == device.uniqueID {
                self.heldWhiteBalance = nil
                device.whiteBalanceMode = .continuousAutoWhiteBalance
                completion(false)
            } else {
                self.heldWhiteBalance = (device.uniqueID, device.deviceWhiteBalanceGains)
                device.whiteBalanceMode = .locked
                completion(true)
            }
        }
    }

    @MainActor
    func observePhotoReadiness(_ handler: @escaping @Sendable (Bool) -> Void) {
        guard readinessCoordinator == nil else { return }
        let coordinator = AVCapturePhotoOutputReadinessCoordinator(photoOutput: photoOutput)
        let delegate = PhotoReadinessDelegate(handler)
        readinessCoordinator = coordinator
        readinessDelegate = delegate
        coordinator.delegate = delegate
    }
    #endif

    /// Holds white balance at `kelvin` with `tint`, or with nil gives it back to the camera.
    func setWhiteBalance(kelvin: Int?, tint: Int) {
        sessionQueue.async {
            let wanted = kelvin.map { (kelvin: $0, tint: tint) }
            guard wanted?.kelvin != self.manualWhiteBalance?.kelvin || wanted?.tint != self.manualWhiteBalance?.tint else { return }
            self.manualWhiteBalance = wanted
            if let device = self.videoInput?.device { self.applyWhiteBalance(on: device) }
        }
    }

    /// Call on the session queue with the device unlocked.
    private func applyWhiteBalance(on device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        #if RWATER
        if let held = heldWhiteBalance, held.deviceID == device.uniqueID,
           device.isWhiteBalanceModeSupported(.locked) {
            if device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                var gains = held.gains
                let top = device.maxWhiteBalanceGain
                gains.redGain = min(max(gains.redGain, 1), top)
                gains.greenGain = min(max(gains.greenGain, 1), top)
                gains.blueGain = min(max(gains.blueGain, 1), top)
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            } else {
                device.whiteBalanceMode = .locked
            }
            return
        }
        #endif
        if let manual = manualWhiteBalance, device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
            let values = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(manual.kelvin), tint: Float(manual.tint))
            var gains = device.deviceWhiteBalanceGains(for: values)
            let top = device.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), top)
            gains.greenGain = min(max(gains.greenGain, 1), top)
            gains.blueGain = min(max(gains.blueGain, 1), top)
            device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
        } else if !recordingWhiteBalanceLock, device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance),
                  device.whiteBalanceMode != .continuousAutoWhiteBalance {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        }
    }

    // MARK: Camera Control

    /// Sets the lists on the Camera Control button (iPhone 16 and later). Only a change of the lists
    /// themselves rebuilds the controls; a new selection just moves the pickers.
    func setControlPickers(_ pickers: [ControlPicker]) {
        sessionQueue.async {
            self.controlPickers = pickers
            guard #available(iOS 18.0, *), let device = self.installedControlsDevice else { return }
            if pickers.map(\.titles) != self.installedPickerTitles || pickers.count != self.installedPickerTitles.count {
                self.session.beginConfiguration()
                self.installControls(device: device, force: true)
                self.session.commitConfiguration()
            } else {
                let selections = pickers.map { ($0.title, $0.selected) }
                DispatchQueue.main.async {
                    for (title, index) in selections {
                        (self.indexPickers[title] as? AVCaptureIndexPicker)?.selectedIndex = index
                    }
                }
            }
        }
    }

    /// Zoom and exposure as the system draws them, then the app's own pickers. Call inside a configuration.
    @available(iOS 18.0, *)
    private func installControls(device: AVCaptureDevice, force: Bool = false) {
        guard session.supportsControls else { return }
        guard force || device !== installedControlsDevice || controlPickers.map(\.titles) != installedPickerTitles else { return }
        if controlsDelegate == nil {
            let delegate = CameraControlsDelegate()
            controlsDelegate = delegate
            session.setControlsDelegate(delegate, queue: sessionQueue)
        }
        for control in session.controls { session.removeControl(control) }
        indexPickers = [:]

        var controls: [AVCaptureControl] = [
            AVCaptureSystemZoomSlider(device: device),
            AVCaptureSystemExposureBiasSlider(device: device),
        ]
        for item in controlPickers where !item.titles.isEmpty {
            let picker = AVCaptureIndexPicker(item.title, symbolName: item.symbol, localizedIndexTitles: item.titles)
            picker.selectedIndex = min(max(item.selected, 0), item.titles.count - 1)
            let pick = item.pick
            picker.setActionQueue(.main) { index in pick(index) }
            indexPickers[item.title] = picker
            controls.append(picker)
        }
        for control in controls.prefix(session.maxControlsCount) where session.canAddControl(control) {
            session.addControl(control)
        }
        installedControlsDevice = device
        installedPickerTitles = controlPickers.map(\.titles)
    }

    private func installOutputsIfNeeded() {
        guard !outputsInstalled else { return }
        outputsInstalled = true

        for output in [previewOutput, recordOutput] {
            #if RWATER
            output.videoSettings = [:]
            #else
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            #endif
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(hub, queue: captureQueue)
        }
        if session.canAddOutput(previewOutput) { session.addOutput(previewOutput) }
        // A second video output needs iOS 16 and a capable device. Without it the viewfinder stream is recorded.
        #if !RWATER
        if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        if session.canAddOutput(recordOutput) {
            session.addOutput(recordOutput)
            hasRecordOutput = true
            // Writing is slower than showing; let the recording queue up frames rather than drop them.
            recordOutput.alwaysDiscardsLateVideoFrames = false
        }
        #endif
        hub.setRecordOutput(hasRecordOutput ? recordOutput : nil)
        configureOutputDimensions()
    }

    /// Whether the recording has a video output of its own. Past 60 fps it does not: two outputs at 4K 120 fps are
    /// more than the camera can run, so the viewfinder's frames are recorded (the hub handles a single stream).
    private func setRecordStream(separate: Bool) {
        guard separate != hasRecordOutput else { return }
        if separate {
            guard session.canAddOutput(recordOutput) else { return }
            session.addOutput(recordOutput)
            // Writing is slower than showing; let the recording queue up frames rather than drop them.
            recordOutput.alwaysDiscardsLateVideoFrames = false
        } else {
            session.removeOutput(recordOutput)
        }
        hasRecordOutput = separate
        hub.setRecordOutput(separate ? recordOutput : nil)
        configureOutputDimensions()
    }

    /// The ISP scales only the viewfinder. The recording output always delivers the full chosen format;
    /// a single-output fallback also stays full resolution, since those frames become the recording.
    private func configureOutputDimensions() {
        #if RWATER
        for output in [previewOutput, recordOutput] {
            output.automaticallyConfiguresOutputBufferDimensions = false
            output.deliversPreviewSizedOutputBuffers = output === previewOutput && hasRecordOutput
        }
        #endif
    }

    private func swapInput(to device: AVCaptureDevice, position: AVCaptureDevice.Position) {
        #if RWATER
        guard let input = cameraInputs[device.uniqueID] ?? (try? AVCaptureDeviceInput(device: device)) else { return }
        cameraInputs[device.uniqueID] = input
        #else
        guard let input = try? AVCaptureDeviceInput(device: device) else { return }
        #endif
        let old = videoInput
        if let old { session.removeInput(old) }
        if session.canAddInput(input) {
            session.addInput(input)
            videoInput = input
            currentPosition = position
            lensZoomFactors = position == .back ? zoomFactors(of: device) : [.wide: 1]
        } else if let old, session.canAddInput(old) {
            session.addInput(old)
        }
    }

    private func setFormat(_ format: AVCaptureDevice.Format, appleLog: Bool, log2: Bool = false, on device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.activeFormat != format { device.activeFormat = format }
            activeAppleLog2 = applyColorSpace(appleLog: appleLog, log2: log2, on: device)
        } catch {
            // The device keeps its previous format.
        }
    }

    private func setColorSpace(appleLog: Bool, on device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        applyColorSpace(appleLog: appleLog, on: device)
        device.unlockForConfiguration()
    }

    /// Call with the device locked. Returns true when Apple Log 2 is what was set.
    @discardableResult
    private func applyColorSpace(appleLog: Bool, log2: Bool = false, on device: AVCaptureDevice) -> Bool {
        let supported = device.activeFormat.supportedColorSpaces
        var wanted: AVCaptureColorSpace = appleLog && supported.contains(.appleLog) ? .appleLog : .sRGB
        var usesLog2 = false
        // `.appleLog2` exists from the iOS 26 SDK (Xcode 26) on; older toolchains build without it.
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), appleLog, log2, supported.contains(.appleLog2) {
            wanted = .appleLog2
            usesLog2 = true
        }
        #endif
        if supported.contains(wanted), device.activeColorSpace != wanted { device.activeColorSpace = wanted }
        return usesLog2
    }

    /// Whether this iPhone has Apple Log 2 at all, for the setting.
    static var supportsAppleLog2: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let back = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            return back?.formats.contains { $0.supportedColorSpaces.contains(.appleLog2) } ?? false
        }
        #endif
        return false
    }

    private func setPixelFormat(tenBit: Bool, nativeSDRRecording: Bool = false, prefer420: Bool = false) {
        for output in hasRecordOutput ? [previewOutput, recordOutput] : [previewOutput] {
            let available = output.availableVideoPixelFormatTypes
            let wanted: OSType
            if tenBit, prefer420, available.contains(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) {
                wanted = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            } else if tenBit, available.contains(kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange) {
                wanted = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            } else if tenBit, available.contains(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) {
                wanted = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            } else if nativeSDRRecording, available.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
                wanted = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            } else {
                #if RWATER
                guard !tenBit, available.contains(kCVPixelFormatType_32BGRA) else {
                    output.videoSettings = [:]
                    continue
                }
                #endif
                wanted = kCVPixelFormatType_32BGRA
            }
            let current = (output.videoSettings?[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
            if current != wanted {
                output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: wanted]
            }
        }
    }

    /// 12 MP photos (or the closest the format offers), and ProRAW where the format supports it unless Bayer RAW is wanted.
    /// `lean` keeps the photo output to its smallest size, without ProRAW, for video formats that need the camera's whole budget.
    private func configurePhotoOutput(device: AVCaptureDevice, resolution: PhotoResolution, rawFormat: RAWFormat, wantsRAW: Bool, lean: Bool = false) {
        let dimensions = device.activeFormat.supportedMaxPhotoDimensions
        #if RWATER
        if photoOutput.maxPhotoQualityPrioritization != .quality { photoOutput.maxPhotoQualityPrioritization = .quality }
        let responsive = !lean && !wantsRAW
        if photoOutput.isZeroShutterLagSupported, photoOutput.isZeroShutterLagEnabled != responsive {
            photoOutput.isZeroShutterLagEnabled = responsive
        }
        if photoOutput.isResponsiveCaptureSupported, photoOutput.isResponsiveCaptureEnabled != responsive {
            photoOutput.isResponsiveCaptureEnabled = responsive
        }
        let deferred = responsive && resolution == .mp24 && dimensions.contains { $0.width == 5712 && $0.height == 4284 }
            && photoOutput.isAutoDeferredPhotoDeliverySupported
        if photoOutput.isAutoDeferredPhotoDeliveryEnabled != deferred { photoOutput.isAutoDeferredPhotoDeliveryEnabled = deferred }
        #endif
        // Bayer RAW is the sensor's plain 12 MP frame and only a single camera offers it: the combined back camera
        // (the one that switches lenses) has none, so there ProRAW is saved instead, at the size set. On a single
        // camera a 48 MP setting is held at 12 MP while Bayer RAW is on, as the camera has no Bayer RAW above that.
        #if RWATER
        let limit = (wantsRAW && rawFormat == .bayer) || (resolution == .mp24 && !deferred)
            ? FormatChooser.preferredPhotoPixels : (resolution.pixelLimit ?? Int.max)
        #else
        let bayerOnly = wantsRAW && rawFormat == .bayer && !device.isVirtualDevice
        let limit = bayerOnly ? FormatChooser.preferredPhotoPixels : (resolution.pixelLimit ?? Int.max)
        #endif
        let fitting = dimensions.filter { Int($0.width) * Int($0.height) <= limit }
        let pixels: (CMVideoDimensions) -> Int = { Int($0.width) * Int($0.height) }
        let smallest = dimensions.min(by: { pixels($0) < pixels($1) })
        if let best = lean ? smallest : (fitting.max(by: { pixels($0) < pixels($1) }) ?? smallest) {
            let current = photoOutput.maxPhotoDimensions
            if current.width != best.width || current.height != best.height { photoOutput.maxPhotoDimensions = best }
        }
        #if RWATER
        let proRAW = wantsRAW && !lean && rawFormat == .proRAW && photoOutput.isAppleProRAWSupported
        #else
        let proRAW = wantsRAW && !lean && photoOutput.isAppleProRAWSupported && (rawFormat == .proRAW || device.isVirtualDevice)
        #endif
        if proRAW != photoOutput.isAppleProRAWEnabled {
            photoOutput.isAppleProRAWEnabled = proRAW
        }
    }

    /// Where each lens of a virtual device takes over: the first constituent at zoom 1, the next ones at the switch-over factors.
    private func zoomFactors(of device: AVCaptureDevice) -> [LensID: Double] {
        let constituents = device.isVirtualDevice ? device.constituentDevices : [device]
        let switchOver = device.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue)
        var result: [LensID: Double] = [:]
        for (index, constituent) in constituents.enumerated() {
            let lens: LensID?
            switch constituent.deviceType {
            case .builtInUltraWideCamera: lens = .ultraWide
            case .builtInWideAngleCamera: lens = .wide
            case .builtInTelephotoCamera: lens = .telephoto
            default: lens = nil
            }
            guard let lens else { continue }
            result[lens] = index == 0 ? 1.0 : (index - 1 < switchOver.count ? switchOver[index - 1] : 1.0)
        }
        if result[.wide] == nil { result[.wide] = result.values.min() ?? 1 }
        return result
    }

    // MARK: Microphone

    /// The microphone runs in its own session, started only in video mode so the indicator stays off for photos.
    private func setMicrophone(enabled: Bool) {
        audioQueue.async {
            guard enabled else {
                if self.audioSession.isRunning { self.audioSession.stopRunning() }
                return
            }
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
            if self.audioSession.inputs.isEmpty {
                self.audioSession.beginConfiguration()
                if let mic = AVCaptureDevice.default(for: .audio),
                   let input = try? AVCaptureDeviceInput(device: mic),
                   self.audioSession.canAddInput(input) {
                    self.audioSession.addInput(input)
                }
                if self.audioSession.canAddOutput(self.audioOutput) {
                    self.audioSession.addOutput(self.audioOutput)
                    self.audioOutput.setSampleBufferDelegate(self.hub, queue: self.captureQueue)
                }
                self.audioSession.commitConfiguration()
            }
            if !self.audioSession.isRunning { self.audioSession.startRunning() }
            // The first call can take a second or more, so it is done here rather than when recording starts.
            if self.audioSettings == nil, !self.audioSession.inputs.isEmpty {
                self.audioSettings = self.audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
            }
        }
    }

    private func configureConnections(_ config: Config) {
        let recordMode: AVCaptureVideoStabilizationMode = switch config.stabilization {
        case .off: .off
        case .standard: .standard
        case .cinematic: .cinematic
        }
        if hasRecordOutput {
            // The viewfinder is never stabilized; the recording always is, so switching modes changes nothing.
            configure(previewOutput.connection(with: .video), stabilization: .off)
            configure(recordOutput.connection(with: .video), stabilization: recordMode)
        } else {
            configure(previewOutput.connection(with: .video), stabilization: config.mode == .video ? recordMode : .off)
        }
        if let connection = photoOutput.connection(with: .video) { rotate(connection) }
    }

    private func configure(_ connection: AVCaptureConnection?, stabilization: AVCaptureVideoStabilizationMode) {
        guard let connection else { return }
        rotate(connection)
        var supported = stabilization
        if stabilization != .off, let format = videoInput?.device.activeFormat, !format.isVideoStabilizationModeSupported(stabilization) {
            supported = format.isVideoStabilizationModeSupported(.standard) ? .standard : .off
        }
        if connection.isVideoStabilizationSupported, connection.preferredVideoStabilizationMode != supported {
            connection.preferredVideoStabilizationMode = supported
        }
    }

    private func configureDevice(_ config: Config, device: AVCaptureDevice, rampZoom: Bool = false) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            let fps = config.mode == .video ? Double(config.format.fps) : 30
            let supported = device.activeFormat.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
            if supported {
                let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
                // The photo viewfinder may slow down to 10 fps in the dark, as the system camera does, so
                // the exposure can run up to 1/10 s instead of 1/30 and a dim room is not black.
                let slowest = CMTime(value: 1, timescale: 10)
                let canSlow = config.mode == .photo
                    && device.activeFormat.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 10 }
                let longest = canSlow ? slowest : duration
                if device.activeVideoMinFrameDuration != duration { device.activeVideoMinFrameDuration = duration }
                if device.activeVideoMaxFrameDuration != longest { device.activeVideoMaxFrameDuration = longest }
            }

            // A zoom that changes on a running camera glides, so a lens change is as smooth as on the stock camera.
            moveZoom(to: clampedZoom(zoomFactor(lens: config.lens, digital: config.digitalZoom), for: device), on: device, move: rampZoom ? .glide : .jump)
            let bias = min(max(Float(config.exposureBias), device.minExposureTargetBias), device.maxExposureTargetBias)
            #if RWATER
            if abs(device.exposureTargetBias - bias) > 0.001 { device.setExposureTargetBias(bias) }
            #else
            device.setExposureTargetBias(bias)
            #endif
        } catch {
            // The device keeps its previous configuration.
        }
    }

    /// The combined back camera hops to the ultra wide by itself when the subject is close (macro). Unless the user
    /// wants that, it is held to switching only when the zoom changes, which is what the lens chips and a pinch do.
    private func applyMacroBehavior(autoMacro: Bool, on device: AVCaptureDevice) {
        guard device.isVirtualDevice else { return }
        let behavior: AVCaptureDevice.PrimaryConstituentDeviceSwitchingBehavior = autoMacro ? .auto : .restricted
        let conditions: AVCaptureDevice.PrimaryConstituentDeviceRestrictedSwitchingBehaviorConditions = autoMacro ? [] : [.videoZoomChanged]
        // A device that cannot switch by itself reports .unsupported.
        guard device.primaryConstituentDeviceSwitchingBehavior != .unsupported,
              device.primaryConstituentDeviceSwitchingBehavior != behavior
                || (!autoMacro && device.primaryConstituentDeviceRestrictedSwitchingBehaviorConditions != conditions),
              (try? device.lockForConfiguration()) != nil
        else { return }
        device.setPrimaryConstituentDeviceSwitchingBehavior(behavior, restrictedSwitchingBehaviorConditions: conditions)
        device.unlockForConfiguration()
    }

    private func zoomFactor(lens: LensID, digital: Double) -> Double {
        (lens == .front ? 1.0 : (lensZoomFactors[lens] ?? 1.0)) * digital
    }

    private func clampedZoom(_ zoom: Double, for device: AVCaptureDevice) -> CGFloat {
        let upper = min(device.maxAvailableVideoZoomFactor, 30)
        return CGFloat(min(max(zoom, Double(device.minAvailableVideoZoomFactor)), Double(upper)))
    }

    /// 35 mm equivalent focal lengths, anchored to 24 mm for the main lens and scaled by where each lens takes over.
    private func focalLengths() -> [LensID: Double] {
        // On a single camera (Bayer RAW) the lenses are still offered: they are read from the combined camera.
        var factors = lensZoomFactors
        if let device = videoInput?.device, !device.isVirtualDevice, currentPosition == .back, let combined = backDevice(), combined.isVirtualDevice {
            factors = zoomFactors(of: combined)
        }
        let wideZoom = factors[.wide] ?? 1
        var result: [LensID: Double] = [:]
        for (lens, zoom) in factors { result[lens] = 24 * zoom / wideZoom }
        return result.isEmpty ? ZoomStop.defaultFocalLengths : result
    }

    // MARK: Live adjustments

    /// How the camera gets to a new zoom.
    enum ZoomMove {
        /// At once: a new camera or format, which starts from its own zoom anyway.
        case jump
        /// A chip tap: the camera ramps to the new zoom in about half a second and hands over lenses on the way.
        case glide
        /// A finger on the zoom: each new value is followed quickly but smoothly, so the picture does not step.
        case follow
    }

    /// Call with the device locked.
    private func moveZoom(to target: CGFloat, on device: AVCaptureDevice, move: ZoomMove) {
        // Ramps only make sense on a running virtual camera that switches lenses itself; a single camera just goes there.
        #if RWATER
        let direct = move != .glide
        #else
        let direct = move == .jump
        #endif
        guard !direct, session.isRunning else {
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            if device.videoZoomFactor != target { device.videoZoomFactor = target }
            return
        }
        let current = Double(device.videoZoomFactor)
        let octaves = abs(log2(Double(target) / max(current, 0.01)))
        guard octaves > 0.002 else {
            if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
            device.videoZoomFactor = target
            return
        }
        // Rates are in powers of two per second: a glide takes about 0.45 s whatever the distance.
        let rate: Float = move == .glide ? Float(min(max(octaves / 0.45, 1.5), 12)) : 8
        device.ramp(toVideoZoomFactor: target, withRate: rate)
    }

    /// Switches lens or zooms. With the virtual device this is only a zoom change, so it is instant.
    func setZoom(lens: LensID, digital: Double, move: ZoomMove = .jump) {
        #if RWATER
        // A pinch/held housing key can outpace a session reconfiguration. Keep one latest target,
        // instead of replaying every stale zoom command after the session queue becomes free.
        zoomLock.lock()
        pendingZoom = (lens, digital, move)
        let needsScheduling = !zoomScheduled
        zoomScheduled = true
        zoomLock.unlock()
        guard needsScheduling else { return }
        #endif
        sessionQueue.async {
            #if RWATER
            self.zoomLock.lock()
            let request = self.pendingZoom
            self.pendingZoom = nil
            self.zoomScheduled = false
            self.zoomLock.unlock()
            guard let request else { return }
            let (lens, digital, move) = request
            #endif
            guard let device = self.videoInput?.device else { return }
            // Setting or ramping the zoom of a device that is not locked raises an exception, so a failed lock ends it here.
            guard (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let target = self.clampedZoom(self.zoomFactor(lens: lens, digital: digital), for: device)
            guard target.isFinite, target >= 1 else { return }
            self.moveZoom(to: target, on: device, move: move)
        }
    }

    func setExposureBias(_ bias: Double) {
        sessionQueue.async {
            guard let device = self.videoInput?.device else { return }
            try? device.lockForConfiguration()
            let clamped = min(max(Float(bias), device.minExposureTargetBias), device.maxExposureTargetBias)
            device.setExposureTargetBias(clamped)
            device.unlockForConfiguration()
        }
    }

    func setLocked(_ locked: Bool) {
        sessionQueue.async {
            self.userLocked = locked
            if !locked { self.resetGlide() }
            guard let device = self.videoInput?.device else { return }
            // Unlocking hands exposure back to AutoMotion when it runs.
            if !locked, self.motionEnabled {
                try? device.lockForConfiguration()
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                device.unlockForConfiguration()
                return
            }
            try? device.lockForConfiguration()
            let focus: AVCaptureDevice.FocusMode = locked ? .locked : .continuousAutoFocus
            let exposure: AVCaptureDevice.ExposureMode = locked ? .locked : .continuousAutoExposure
            #if RWATER
            if !locked, let position = self.manualFocusPosition, device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: position, completionHandler: nil)
            } else if device.isFocusModeSupported(focus) { device.focusMode = focus }
            #else
            if device.isFocusModeSupported(focus) { device.focusMode = focus }
            #endif
            if device.isExposureModeSupported(exposure) { device.exposureMode = exposure }
            device.unlockForConfiguration()
        }
    }

    /// Use the selected physical lens and avoid face-driven focus jumps in the housing.
    /// A physical camera does NOT establish that LiDAR-assisted AF is off. AVFoundation exposes no
    /// documented LiDAR-off control here; depth output and virtual-camera switching are separate features.
    private func configureSingleCameraFocus(_ device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        #if !RWATER
        if device.responds(to: NSSelectorFromString("isContinuousZoomWithDepthSupported")),
           device.responds(to: NSSelectorFromString("setContinuousZoomWithDepthEnabled:")),
           (device.value(forKey: "continuousZoomWithDepthSupported") as? Bool) == true {
            device.setValue(false, forKey: "continuousZoomWithDepthEnabled")
        }
        #endif
        // Fish and divers' masks are not faces: no face-driven focus jumps.
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false
            device.isFaceDrivenAutoFocusEnabled = false
        }
        #if RWATER
        // Restore the desired focus mode on a new device/format, before queued capture is allowed.
        // Normal operation stays automatic. A manual lens position is used only if the user requested it.
        guard !userLocked else { return }
        if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = .none }
        if let position = manualFocusPosition, device.isLockingFocusWithCustomLensPositionSupported {
            device.setFocusModeLocked(lensPosition: position, completionHandler: nil)
        } else if device.isFocusModeSupported(.continuousAutoFocus) {
            manualFocusPosition = nil
            device.focusMode = .continuousAutoFocus
        }
        #endif
    }

    /// Diagnostics for RWater: the camera's Objective-C properties and methods (public and internal) whose names
    /// mention focus, depth or the LiDAR scanner, with the current value of the yes/no and number properties.
    /// It only reads; it is there to find whether this iPhone has a switch for LiDAR-assisted focus.
    func focusInternals() -> [String] {
        guard let device = videoInput?.device else { return ["No camera running"] }
        let pattern = try? NSRegularExpression(pattern: "focus|depth|lidar|jasper|tof|distance|range|pdaf|assist", options: [.caseInsensitive])
        func matches(_ name: String) -> Bool {
            pattern?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
        }
        var lines = ["Device: \(device.localizedName) · \(NSStringFromClass(type(of: device)))", "AF system: \(device.activeFormat.autoFocusSystem.rawValue) (0 none, 1 contrast, 2 phase)"]
        var seen = Set<String>()
        var cls: AnyClass? = type(of: device)
        while let current = cls, current != NSObject.self {
            let className = NSStringFromClass(current)
            var count: UInt32 = 0
            if let list = class_copyPropertyList(current, &count) {
                for i in 0 ..< Int(count) {
                    let name = String(cString: property_getName(list[i]))
                    guard matches(name), seen.insert("p" + name).inserted else { continue }
                    let attributes = property_getAttributes(list[i]).map { String(cString: $0) } ?? ""
                    var value = ""
                    // Only plain yes/no and number properties are read; objects are left alone.
                    if let type = attributes.split(separator: ",").first,
                       ["TB", "Tc", "Ti", "Tq", "TQ", "Tf", "Td", "TI", "Tl", "TL"].contains(String(type)),
                       device.responds(to: NSSelectorFromString(name)) {
                        value = " = \(device.value(forKey: name).map { "\($0)" } ?? "nil")"
                    }
                    let writable = attributes.contains(",R") ? "" : " [rw]"
                    lines.append("\(className).\(name)\(value)\(writable)")
                }
                free(list)
            }
            if let methods = class_copyMethodList(current, &count) {
                for i in 0 ..< Int(count) {
                    let name = NSStringFromSelector(method_getName(methods[i]))
                    guard matches(name), name.hasPrefix("set") || name.contains(":"), seen.insert("m" + name).inserted else { continue }
                    lines.append("\(className) -\(name)")
                }
                free(methods)
            }
            cls = class_getSuperclass(current)
        }
        return lines
    }

    func setManualFocus(_ position: Float?) {
        sessionQueue.async {
            self.manualFocusPosition = position.map { min(max($0, 0), 1) }
            guard let device = self.videoInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if let position, device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: min(max(position, 0), 1), completionHandler: nil)
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
        }
    }

    /// `point` is in the device's coordinate space: (0,0) top-left to (1,1) bottom-right of the landscape sensor.
    func focus(at point: CGPoint, lockAfter: Bool) {
        sessionQueue.async {
            guard let device = self.videoInput?.device else { return }
            try? device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = point
                device.focusMode = lockAfter ? .autoFocus : .continuousAutoFocus
            }
            // AutoMotion owns exposure while it runs; a tap only moves the focus.
            if !self.motionEnabled, device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
                device.exposurePointOfInterest = point
                device.exposureMode = lockAfter ? .autoExpose : .continuousAutoExposure
            }
            device.unlockForConfiguration()
        }
    }

    // MARK: Photo

    func capturePhoto(flash: FlashMode, wantsRAW: Bool, rawFormat: RAWFormat, quality: PhotoCaptureQuality? = nil, nativeOrientation: DeviceOrientation? = nil, mirror: Bool = false, completion: @escaping @Sendable (PhotoOutcome) -> Void) {
        sessionQueue.async {
            #if RWATER
            guard self.photoOutput.connection(with: .video)?.isActive == true else {
                completion(PhotoOutcome(error: CocoaError(.featureUnsupported, userInfo: [
                    NSLocalizedDescriptionKey: "Выход для фото недоступен. Переключите режим камеры."
                ])))
                return
            }
            #endif
            let codec: AVVideoCodecType = self.photoOutput.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg
            let settings: AVCapturePhotoSettings
            let rawTypes = wantsRAW ? self.photoOutput.availableRawPhotoPixelFormatTypes : []
            let bayer = rawTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
            let proRAW = rawTypes.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
            #if RWATER
            let rawType = rawFormat == .proRAW ? proRAW : bayer
            if wantsRAW, rawType == nil {
                completion(PhotoOutcome(rawNote: "\(rawFormat.label) недоступен на этом объективе. Выберите другой формат или объектив."))
                return
            }
            #else
            let rawType = rawFormat == .bayer ? bayer ?? proRAW : proRAW ?? bayer
            #endif
            var skipped: String?
            if wantsRAW, let rawType {
                settings = AVCapturePhotoSettings(rawPixelFormatType: rawType, processedFormat: [AVVideoCodecKey: codec])
                #if RWATER
                settings.photoQualityPrioritization = rawFormat == .proRAW ? .quality : .speed
                #else
                // Above 12 MP the camera merges frames for the full size; "speed" would hold it to the binned frame.
                let big = Int(self.photoOutput.maxPhotoDimensions.width) * Int(self.photoOutput.maxPhotoDimensions.height) > FormatChooser.preferredPhotoPixels
                settings.photoQualityPrioritization = big ? .balanced : .speed
                #endif
            } else {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
                if wantsRAW {
                    let size = self.photoOutput.maxPhotoDimensions
                    skipped = "this camera offers no RAW at \(size.width)×\(size.height) (\(rawTypes.count) RAW types, ProRAW \(self.photoOutput.isAppleProRAWEnabled ? "on" : "off"))."
                }
            }

            if let quality, !wantsRAW {
                settings.photoQualityPrioritization = switch quality {
                case .speed: .speed
                case .balanced: .balanced
                case .quality: .quality
                }
            }
            let flashMode: AVCaptureDevice.FlashMode = switch flash {
            case .off: .off
            case .auto: .auto
            case .on: .on
            }
            if self.photoOutput.supportedFlashModes.contains(flashMode) { settings.flashMode = flashMode }
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions

            if let connection = self.photoOutput.connection(with: .video) {
                if let nativeOrientation {
                    let angle = CGFloat(nativeOrientation.captureRotation(portraitAngle: Double(self.portraitAngle)))
                    if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
                    if connection.isVideoMirroringSupported {
                        connection.automaticallyAdjustsVideoMirroring = false
                        connection.isVideoMirrored = mirror
                    }
                } else { self.rotate(connection) }
            }

            let id = settings.uniqueID
            let rawSkipped = skipped
            let delegate = PhotoCaptureDelegate { outcome in
                self.sessionQueue.async { self.photoDelegates[id] = nil }
                var outcome = outcome
                #if RWATER
                if wantsRAW, rawFormat == .bayer, let pixels = outcome.rawPixelCount,
                   !(10_000_000 ... FormatChooser.preferredPhotoPixels).contains(pixels) {
                    completion(.init(rawNote: "Камера не вернула Bayer RAW 12 МП."))
                    return
                }
                #endif
                if wantsRAW, outcome.raw == nil, outcome.processed != nil {
                    outcome.rawNote = rawSkipped ?? "the camera returned no RAW file."
                }
                completion(outcome)
            }
            self.photoDelegates[id] = delegate
            self.photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    // MARK: Video

    func startRecording(url: URL, fps: Int, quarterTurns: Int = 0, keepsLog: Bool = false, bitrate: VideoBitrate = .automatic, style: FrameHub.RecordingStyle = .preview, onStart: @escaping @Sendable () -> Void, onFail: @escaping @Sendable (Error) -> Void) {
        // The audio queue owns the microphone session and its cached writer settings.
        audioQueue.async {
            let settings = self.audioSession.isRunning ? self.audioSettings : nil
            self.hub.startRecording(url: url, fps: fps, quarterTurns: quarterTurns, keepsLog: keepsLog, bitrate: bitrate, style: style, audioSettings: settings, onStart: onStart, onFail: onFail)
        }
    }

    func stopRecording(completion: @escaping @Sendable (URL?, Error?) -> Void) {
        hub.stopRecording(completion: completion)
    }
}

#if RWATER
private final class PhotoReadinessDelegate: NSObject, AVCapturePhotoOutputReadinessCoordinatorDelegate {
    let update: @Sendable (Bool) -> Void

    init(_ update: @escaping @Sendable (Bool) -> Void) { self.update = update }

    func readinessCoordinator(_ coordinator: AVCapturePhotoOutputReadinessCoordinator,
                              captureReadinessDidChange captureReadiness: AVCapturePhotoOutput.CaptureReadiness) {
        update(captureReadiness == .ready)
    }
}
#endif

private final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private var raw: Data?
    private var processed: Data?
    private var failure: Error?
    #if RWATER
    private var deferredProxy: Data?
    #endif
    private let completion: (CaptureSessionController.PhotoOutcome) -> Void

    init(completion: @escaping (CaptureSessionController.PhotoOutcome) -> Void) {
        self.completion = completion
    }

    #if RWATER
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCapturingDeferredPhotoProxy photo: AVCaptureDeferredPhotoProxy?, error: Error?) {
        failure = error
        deferredProxy = photo?.fileDataRepresentation()
    }
    #endif

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            failure = error
            return
        }
        if photo.isRawPhoto {
            raw = photo.fileDataRepresentation()
        } else {
            processed = photo.fileDataRepresentation()
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        var outcome = CaptureSessionController.PhotoOutcome(raw: raw, processed: processed, error: error ?? failure)
        #if RWATER
        outcome.deferredProxy = deferredProxy
        if raw != nil {
            let size = resolvedSettings.rawPhotoDimensions
            outcome.rawPixelCount = Int(size.width) * Int(size.height)
        }
        #endif
        completion(outcome)
    }
}

/// Camera Control needs a delegate on the session; RCamera keeps its own interface as it is meanwhile.
@available(iOS 18.0, *)
private final class CameraControlsDelegate: NSObject, AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}
