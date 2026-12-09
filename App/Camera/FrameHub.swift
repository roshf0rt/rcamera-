import AVFoundation
import CameraCore
import CoreGraphics
import CoreImage
import QuartzCore

/// Receives camera frames on the capture queue, crops them to the chosen aspect, grades them on the GPU,
/// then shows the result and (when recording) writes it to disk.
///
/// With two video outputs (iOS 16+ on most devices) the viewfinder stream is unstabilized, so it has no
/// delay, and a second stream carries stabilized frames for the recording only. Lampa does the same
/// ("stream stabilization" and "recorder stabilization"). With one output, that output does both.
final class FrameHub: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate,
    @unchecked Sendable {
    struct Geometry {
        var source: CGSize
        var crop: CropRect
    }

    enum RecordingStyle: Sendable {
        case preview
        case original
        var usesPreview: Bool { if case .preview = self { return true }; return false }
    }
    private var recordingStyle = RecordingStyle.preview

    private struct PendingRecording {
        var url: URL
        var fps: Int
        var bitrate: VideoBitrate
        var style: RecordingStyle
        /// The phone held sideways: the file says to show the frames turned.
        var quarterTurns: Int
        /// Apple Log frames are written as they come, not graded.
        var keepsLog: Bool
        var audioSettings: [String: Any]?
        /// Frames captured before the button press are dropped. Stabilization delays frames, so some arrive late.
        var requestTime: CMTime
        var onStart: () -> Void
        var onFail: (Error) -> Void
    }

    let displayLayer = AVSampleBufferDisplayLayer()

    private let queue: DispatchQueue
    private lazy var grader = MetalGrader.shared
    /// Used only if Metal is unavailable: crops without the look.
    private let fallbackContext = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
    private let lock = NSLock()

    private var look = FilmLook.identity
    private var fade: Fade?
    private static let fadeDuration: CFTimeInterval = 0.3

    /// The looks being faded out, and when the fade began.
    private struct Fade {
        var look: FilmLook
        var logLook: FilmLook?
        var start: CFTimeInterval
    }
    private var logLook: FilmLook?
    /// Viewfinder aids. Never drawn into a recording.
    private var assist = AssistPass()
    private var assistFrame = 0
    private var lastCountTime = CMTime.invalid
    private var onScopes: ((CGImage?, Histogram?) -> Void)?
    /// Gets the share of clipped highlights in Apple Log frames (`HighlightMeter`), four times a second.
    private var onHighlights: ((Double) -> Void)?
    private var lastHighlightTime = CMTime.invalid
    private var onBrightness: ((Double) -> Void)?
    private var lastBrightnessTime = CMTime.invalid
    /// At more than 60 fps the viewfinder is drawn at this many frames per second, so the grader has the
    /// time for the recording. Zero draws every frame.
    private var previewRate = 0.0
    private var lastPreviewTime = CMTime.invalid
    private var aspect: AspectOption? = .ratio4x3
    private var mirror = false
    private var nativePreview = false
    private weak var recordOutput: AVCaptureOutput?
    private var geometry: Geometry?
    private var pending: PendingRecording?
    private var recorder: VideoRecorder?
    private var startNotification: (() -> Void)?
    private var recordingFailure: ((Error) -> Void)?
    private var deliveredFrames = 0
    #if RWATER
    private var lastOpenGateLogFrame = (count: 0, width: 0, height: 0)
    private var clippingHandler: (@Sendable (RGBClipping) -> Void)?
    private var lastClippingSample: CFTimeInterval = 0
    #endif
    /// Reuse the display format until pixel format, dimensions or color attachments change.
    private var displayFormat: CMVideoFormatDescription?

    private let previewPool = PixelBufferPool()
    private let recordPool = PixelBufferPool()

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
        displayLayer.videoGravity = .resizeAspectFill
    }

    /// `logLook` grades 10-bit Apple Log frames; everything else uses `look`.
    /// A change of LUT crossfades over `fadeDuration`, so switching presets feels smooth rather than abrupt.
    func configure(look: FilmLook, logLook: FilmLook?, aspect: AspectOption?, mirror: Bool, crossfade: Bool = true, nativePreview: Bool = false) {
        lock.lock()
        let lutChanged = look.lutIdentity != self.look.lutIdentity
            || logLook?.lutIdentity != self.logLook?.lutIdentity
        if !crossfade { fade = nil }
        else if lutChanged, deliveredFrames > 0 {
            fade = Fade(look: self.look, logLook: self.logLook, start: CACurrentMediaTime())
        }
        self.look = look
        self.logLook = logLook
        self.aspect = aspect
        self.mirror = mirror
        self.nativePreview = nativePreview
        lock.unlock()
    }

    /// Limits how often the viewfinder is redrawn; zero draws every frame.
    func setPreviewRate(_ framesPerSecond: Double) {
        lock.lock()
        previewRate = framesPerSecond
        lock.unlock()
    }

    /// Called on the capture queue with a new waveform picture and histogram (whichever is on), about
    /// fifteen times a second.
    func setScopesHandler(_ handler: ((CGImage?, Histogram?) -> Void)?) {
        lock.lock()
        onScopes = handler
        lock.unlock()
    }

    /// Called on the capture queue with the share of clipped highlights in Apple Log frames; nil stops it.
    func setHighlightHandler(_ handler: ((Double) -> Void)?) {
        lock.lock()
        onHighlights = handler
        lastHighlightTime = .invalid
        lock.unlock()
    }

    /// About 2000 luma samples spread over a 10-bit frame, as levels 0...1 of the video range.
    /// The picture's mean brightness (0 black … 1 white of the video range) a few times a second, from the
    /// viewfinder stream: AutoMotion checks its meter against what the picture actually looks like.
    func setBrightnessHandler(_ handler: ((Double) -> Void)?) {
        lock.lock()
        onBrightness = handler
        lastBrightnessTime = .invalid
        lock.unlock()
    }

    private static func meanLuma(_ buffer: CVPixelBuffer) -> Double? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let tenBit = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                      kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange].contains(format)
        let eightBit = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange].contains(format)
        guard tenBit || eightBit, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width > 0, height > 0 else { return nil }
        let videoRange = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let columns = 32, rows = 20
        var sum = 0.0
        for row in 0 ..< rows {
            let y = (row * height + height / 2) / rows
            let line = base.advanced(by: y * rowBytes)
            for column in 0 ..< columns {
                let x = (column * width + width / 2) / columns
                let code: Double
                if tenBit {
                    let value = Double(line.assumingMemoryBound(to: UInt16.self)[x] >> 6)
                    code = videoRange ? (value - 64) / 876 : value / 1023
                } else {
                    let value = Double(line.assumingMemoryBound(to: UInt8.self)[x])
                    code = videoRange ? (value - 16) / 219 : value / 255
                }
                sum += min(max(code, 0), 1)
            }
        }
        return sum / Double(columns * rows)
    }

    private static func lumaLevels(_ buffer: CVPixelBuffer) -> [Double] {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return [] }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        guard width > 0, height > 0 else { return [] }
        let columns = 56, rows = 36
        var levels: [Double] = []
        levels.reserveCapacity(columns * rows)
        for row in 0 ..< rows {
            let y = (row * height + height / 2) / rows
            let line = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt16.self)
            for column in 0 ..< columns {
                let x = (column * width + width / 2) / columns
                // Ten bits in the top of each 16-bit sample.
                levels.append(HighlightMeter.level(videoRangeCode: Int(line[x] >> 6)))
            }
        }
        return levels
    }

    /// Zebra, false colour, focus peaking, the histogram and the waveform for the viewfinder. `quarterTurns`
    /// is how the phone is held, so the waveform's columns run across the picture as it is seen.
    func setAssist(zebra: Bool, falseColor: Bool, peaking: Bool, histogram: Bool, waveform: Bool, quarterTurns: Int) {
        lock.lock()
        assist.zebra = zebra
        assist.falseColor = falseColor
        assist.peaking = peaking
        assist.histogram = histogram
        assist.waveform = waveform
        assist.quarterTurns = quarterTurns
        lock.unlock()
    }

    /// The output whose frames are only recorded. Nil when the viewfinder stream is recorded too.
    func setRecordOutput(_ output: AVCaptureOutput?) {
        lock.lock()
        recordOutput = output
        lock.unlock()
    }

    var currentGeometry: Geometry? {
        lock.lock()
        defer { lock.unlock() }
        return geometry
    }

    /// Viewfinder frames shown so far. Used to keep the switch blur up until fresh frames arrive.
    var frameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deliveredFrames
    }

    #if RWATER
    func setClippingHandler(_ handler: (@Sendable (RGBClipping) -> Void)?) {
        lock.lock()
        clippingHandler = handler
        lock.unlock()
    }

    var openGateLogFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return lastOpenGateLogFrame.count
    }

    func hasFullSizeLogFrame(after count: Int, format: VideoFormat) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let frame = lastOpenGateLogFrame
        return frame.count > count
            && max(frame.width, frame.height) == max(format.width, format.height)
            && min(frame.width, frame.height) == min(format.width, format.height)
    }
    #endif

    // MARK: Recording

    func startRecording(url: URL, fps: Int, quarterTurns: Int = 0, keepsLog: Bool = false, bitrate: VideoBitrate = .automatic, style: RecordingStyle = .preview, audioSettings: [String: Any]?, onStart: @escaping () -> Void, onFail: @escaping (Error) -> Void) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        lock.lock()
        pending = PendingRecording(url: url, fps: fps, bitrate: bitrate, style: style, quarterTurns: quarterTurns, keepsLog: keepsLog, audioSettings: audioSettings, requestTime: now, onStart: onStart, onFail: onFail)
        lock.unlock()
    }

    func stopRecording(completion: @escaping (URL?, Error?) -> Void) {
        lock.lock()
        let recorder = recorder
        let hadPending = pending != nil
        self.recorder = nil
        pending = nil
        recordingStyle = .preview
        startNotification = nil
        recordingFailure = nil
        lock.unlock()

        guard let recorder else {
            completion(nil, hadPending ? RecorderError.noFrames : nil)
            return
        }
        // Appends happen on this queue, so finishing here cannot race with them.
        queue.async { recorder.finish(completion) }
    }

    // MARK: Sample buffers

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            lock.lock()
            let recorder = recorder
            lock.unlock()
            recorder?.appendAudio(sampleBuffer)
            return
        }
        guard let source = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        lock.lock()
        let isLog = Self.isTenBit(source)
        let look = isLog ? (logLook ?? look) : look
        var previous: FilmLook?
        var previousMix: Float = 0
        if let fade {
            let progress = (CACurrentMediaTime() - fade.start) / Self.fadeDuration
            if progress >= 1 {
                self.fade = nil
            } else {
                previous = isLog ? (fade.logLook ?? fade.look) : fade.look
                // Ease out: quick start, gentle landing.
                let remaining = Float(1 - progress)
                previousMix = remaining * remaining
            }
        }
        let aspect = aspect, mirror = mirror, nativePreview = nativePreview
        let separateRecordStream = recordOutput != nil
        let isRecordStream = separateRecordStream && output === recordOutput
        #if RWATER
        if !isRecordStream, aspect == nil, Self.isNativeLog(source) {
            lastOpenGateLogFrame = (lastOpenGateLogFrame.count + 1,
                CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source))
        }
        #endif
        let wantsRecording = recorder != nil || pending != nil
        // Apple Log recordings keep the camera's frames as they come, and the preset is applied afterwards.
        let keepsLog = (recorder?.keepsLog ?? pending?.keepsLog) ?? false
        let style = pending?.style ?? recordingStyle
        let independentRecord = keepsLog || !style.usesPreview
        // The viewfinder may skip frames, unless it is also what gets recorded.
        var skipsFrame = false
        if previewRate > 0, !isRecordStream, separateRecordStream || !wantsRecording || independentRecord {
            if lastPreviewTime.isValid, CMTimeGetSeconds(CMTimeSubtract(time, lastPreviewTime)) < 0.9 / previewRate {
                skipsFrame = true
            } else {
                lastPreviewTime = time
            }
        }
        // The aids go on the viewfinder only; with a single stream they wait until recording stops.
        var frameAssist: AssistPass?
        if !isRecordStream, !assist.isEmpty, separateRecordStream || !wantsRecording {
            assistFrame += 1
            var pass = assist
            pass.phase = assistFrame
            // The scopes count about fifteen times a second, not every frame.
            let due = !lastCountTime.isValid || CMTimeGetSeconds(CMTimeSubtract(time, lastCountTime)) >= 0.066
            pass.counts = pass.hasScopes && due
            if pass.counts { lastCountTime = time }
            frameAssist = pass
        }
        let scopesHandler = onScopes
        #if RWATER
        let clipTime = CACurrentMediaTime()
        let meter = !isRecordStream && clipTime - lastClippingSample >= 0.25 ? clippingHandler : nil
        if meter != nil { lastClippingSample = clipTime }
        #endif
        var highlightHandler: ((Double) -> Void)?
        if isLog, !isRecordStream, let onHighlights,
           !lastHighlightTime.isValid || CMTimeGetSeconds(CMTimeSubtract(time, lastHighlightTime)) >= 0.25 {
            lastHighlightTime = time
            highlightHandler = onHighlights
        }
        var brightnessHandler: ((Double) -> Void)?
        if !isRecordStream, let onBrightness,
           !lastBrightnessTime.isValid || CMTimeGetSeconds(CMTimeSubtract(time, lastBrightnessTime)) >= 0.2 {
            lastBrightnessTime = time
            brightnessHandler = onBrightness
        }
        lock.unlock()
        #if RWATER
        if let meter { meter(RGBClipMeter.sample(source, aspect: aspect)) }
        #endif
        if let brightnessHandler, let luma = Self.meanLuma(source) {
            brightnessHandler(luma)
        }
        if let highlightHandler {
            highlightHandler(HighlightMeter.clippedShare(levels: Self.lumaLevels(source)))
        }
        if !separateRecordStream, wantsRecording, independentRecord {
            if keepsLog {
                record(source, at: time, width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source))
            } else {
                recordStyled(source, at: time, style: style, preview: look, previous: previous, previousMix: previousMix, aspect: aspect, mirror: mirror)
            }
        }
        if skipsFrame { return }

        if isRecordStream {
            guard wantsRecording else { return }
            if keepsLog {
                record(source, at: time, width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source))
                return
            }
            recordStyled(source, at: time, style: style, preview: look, previous: previous, previousMix: previousMix, aspect: aspect, mirror: mirror)
            return
        }

        #if RWATER
        if nativePreview {
            lock.lock()
            deliveredFrames += 1
            lock.unlock()
            return
        }
        // Never queue stale preview frames or spend GPU time grading them. Independent recording above
        // still receives every camera frame, even when the display is temporarily busy.
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        if separateRecordStream || !wantsRecording || independentRecord {
            guard renderer.isReadyForMoreMediaData else { return }
        }
        if look.lutIdentity == FilmLook.identity.lutIdentity, look.grain == 0, look.halation == 0,
           look.adjustments == .neutral, look.overlays.isEmpty, previous == nil, !mirror,
           frameAssist == nil, !isLog {
            let crop = Self.crop(source, aspect: aspect)
            lock.lock()
            geometry = Geometry(source: CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source)), crop: crop)
            deliveredFrames += 1
            lock.unlock()
            enqueueForDisplay(sampleBuffer)
            return
        }
        #endif

        #if RWATER
        let previewLimit: Int? = aspect == nil && isLog ? 1280 : nil
        #else
        let previewLimit: Int? = nil
        #endif
        guard let rendered = render(source, pool: previewPool, look: look, previous: previous, previousMix: previousMix,
                                    aspect: aspect, mirror: mirror, assist: frameAssist, maxDimension: previewLimit) else { return }
        if frameAssist?.counts == true, let scopes = grader?.takeScopes(), scopes.waveform != nil || scopes.histogram != nil {
            scopesHandler?(scopes.waveform.flatMap(Self.image(of:)), scopes.histogram)
        }
        let buffer = rendered.buffer, crop = rendered.crop
        lock.lock()
        geometry = Geometry(source: CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source)), crop: crop)
        deliveredFrames += 1
        lock.unlock()

        display(buffer, at: time)
        if !separateRecordStream, wantsRecording, !independentRecord {
            if keepsLog {
                record(source, at: time, width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source))
            } else {
                record(buffer, at: time, width: crop.width, height: crop.height)
            }
        }
    }

    /// Recording is resolved from the camera frame, never from a Natural-graded preview buffer.
    private func recordStyled(_ source: CVPixelBuffer, at time: CMTime, style: RecordingStyle, preview: FilmLook, previous: FilmLook?, previousMix: Float, aspect: AspectOption?, mirror: Bool) {
        let look: FilmLook
        switch style {
        case .preview: look = preview
        case .original: look = .identity
        }
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let crop = Self.crop(source, aspect: aspect)
        if case .original = style, !mirror, crop.width == width, crop.height == height {
            record(source, at: time, width: width, height: height)
            return
        }
        guard let rendered = render(source, pool: recordPool, look: look,
                                    previous: style.usesPreview ? previous : nil,
                                    previousMix: style.usesPreview ? previousMix : 0,
                                    aspect: aspect, mirror: mirror) else { return }
        record(rendered.buffer, at: time, width: rendered.crop.width, height: rendered.crop.height)
    }

    /// The waveform as a picture, `columns` wide and `levels` high.
    private static func image(of waveform: Waveform) -> CGImage? {
        let pixels = waveform.render()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: waveform.columns,
            height: waveform.levels,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: waveform.columns * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func isTenBit(_ buffer: CVPixelBuffer) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        return format == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    }

    #if RWATER
    private static func isNativeLog(_ buffer: CVPixelBuffer) -> Bool {
        guard isTenBit(buffer) else { return false }
        if #available(iOS 17.2, *) { return CVBufferHasAttachment(buffer, kCVImageBufferLogTransferFunctionKey) }
        return true
    }
    #endif

    private static func crop(_ source: CVPixelBuffer, aspect: AspectOption?) -> CropRect {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        return aspect?.cropRect(sourceWidth: width, sourceHeight: height) ?? CropRect(x: 0, y: 0, width: width, height: height)
    }

    private func render(
        _ source: CVPixelBuffer,
        pool: PixelBufferPool,
        look: FilmLook,
        previous: FilmLook?,
        previousMix: Float,
        aspect: AspectOption?,
        mirror: Bool,
        assist: AssistPass? = nil,
        maxDimension: Int? = nil
    ) -> (buffer: CVPixelBuffer, crop: CropRect)? {
        let crop = Self.crop(source, aspect: aspect)
        let longSide = max(crop.width, crop.height)
        let scale = min(1, Double(maxDimension ?? longSide) / Double(longSide))
        let width = max(2, Int((Double(crop.width) * scale).rounded()) & ~1)
        let height = max(2, Int((Double(crop.height) * scale).rounded()) & ~1)
        guard let output = pool.buffer(width: width, height: height) else { return nil }
        if let grader, grader.grade(source: source, crop: crop, mirror: mirror, look: look, into: output, previous: previous, previousMix: previousMix, assist: assist) {
            return (output, crop)
        }

        // Core Image's origin is bottom-left.
        let sourceHeight = CVPixelBufferGetHeight(source)
        let rect = CGRect(x: crop.x, y: sourceHeight - crop.y - crop.height, width: crop.width, height: crop.height)
        var image = CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()])
            .cropped(to: rect)
            .transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        if mirror {
            image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -CGFloat(crop.width), y: 0))
        }
        if width != crop.width || height != crop.height {
            image = image.transformed(by: CGAffineTransform(scaleX: Double(width) / Double(crop.width),
                y: Double(height) / Double(crop.height)))
        }
        fallbackContext.render(image, to: output)
        return (output, crop)
    }

    private func record(_ buffer: CVPixelBuffer, at time: CMTime, width: Int, height: Int) {
        lock.lock()
        var recorder = recorder
        let pending = pending
        lock.unlock()

        if recorder == nil, let pending {
            if CMTimeCompare(time, pending.requestTime) < 0 { return }
            #if RWATER
            // A buffer from the previous configuration can still be queued at a format switch.
            if pending.keepsLog {
                guard Self.isNativeLog(buffer) else { return }
            }
            #endif
            do {
                recorder = try VideoRecorder(
                    url: pending.url,
                    width: width,
                    height: height,
                    fps: pending.fps,
                    quarterTurns: pending.quarterTurns,
                    keepsLog: pending.keepsLog,
                    pixelFormat: CVPixelBufferGetPixelFormatType(buffer),
                    bitrate: pending.bitrate,
                    audioSettings: pending.audioSettings
                )
            } catch {
                lock.lock()
                self.pending = nil
                lock.unlock()
                pending.onFail(error)
                return
            }
            lock.lock()
            self.recorder = recorder
            recordingStyle = pending.style
            self.pending = nil
            startNotification = pending.onStart
            recordingFailure = pending.onFail
            lock.unlock()
        }

        if let recorder {
            do {
                if try recorder.appendVideo(buffer, at: time) {
                    lock.lock()
                    let notify = startNotification
                    startNotification = nil
                    lock.unlock()
                    notify?()
                }
            } catch {
                lock.lock()
                let report = self.recorder === recorder ? recordingFailure : nil
                if self.recorder === recorder {
                    self.recorder = nil
                    recordingFailure = nil
                    startNotification = nil
                }
                lock.unlock()
                recorder.cancel()
                report?(error)
            }
        }
    }

    // MARK: Display

    private func display(_ buffer: CVPixelBuffer, at time: CMTime) {
        if displayFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(displayFormat!, imageBuffer: buffer) {
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &displayFormat)
        }
        guard let format = displayFormat else { return }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: buffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard let sampleBuffer else { return }
        enqueueForDisplay(sampleBuffer)
    }

    private func enqueueForDisplay(_ sampleBuffer: CMSampleBuffer) {
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        if renderer.isReadyForMoreMediaData { renderer.enqueue(sampleBuffer) }
    }
}

/// BGRA buffers the GPU can write into, recreated when the size changes.
final class PixelBufferPool {
    private var pool: CVPixelBufferPool?
    private var width = 0
    private var height = 0

    func buffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || self.width != width || self.height != height {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var newPool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &newPool)
            pool = newPool
            self.width = width
            self.height = height
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
