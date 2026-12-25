import AVFoundation
import CameraCore
import VideoToolbox

enum RecorderError: LocalizedError {
    case cannotAddInput
    case noFrames
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .cannotAddInput: "This video format cannot be recorded. Choose a lower resolution, frame rate or bitrate."
        case .noFrames: "No video frames arrived. Try again or choose a lower video quality."
        case .encodingFailed: "Video encoding failed. Check free storage and try a lower bitrate."
        }
    }
}

/// Writes already-processed frames and microphone audio into a .mov file.
/// All calls must come from the serial writer queue.
final class VideoRecorder {
    let url: URL

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var frameWritten = false
    private var startTime = CMTime.invalid
    private let fps: Int
    private var lastBuffer: CVPixelBuffer?
    private var lastTime = CMTime.invalid
    /// Frames are the camera's own Apple Log frames, not graded ones.
    let keepsLog: Bool

    /// `quarterTurns` counter-clockwise turns the file asks players to show the portrait frames with,
    /// for a phone held sideways.
    init(url: URL, width: Int, height: Int, fps: Int, quarterTurns: Int = 0, keepsLog: Bool = false, pixelFormat: OSType = kCVPixelFormatType_32BGRA, bitrate: VideoBitrate = .automatic, audioSettings: [String: Any]?) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        // High frame rates get fewer bits per pixel, so the encoder keeps up.
        let bitRate = bitrate.bitsPerSecond(width: width, height: height, fps: fps)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitRate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
        ]
        if keepsLog {
            guard pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                  pixelFormat == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange else {
                throw RecorderError.cannotAddInput
            }
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        // A positive angle shows the frames turned clockwise, so counter-clockwise turns are negative.
        videoInput.transform = CGAffineTransform(rotationAngle: -CGFloat(quarterTurns) * .pi / 2)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(videoInput) else { throw RecorderError.cannotAddInput }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        self.url = url
        self.keepsLog = keepsLog
        self.fps = fps
        self.writer = writer
        self.videoInput = videoInput
        self.adaptor = adaptor
        self.audioInput = audioInput
    }

    /// Returns true when this frame started the recording session.
    func appendVideo(_ buffer: CVPixelBuffer, at time: CMTime) throws -> Bool {
        guard writer.status != .failed, writer.status != .cancelled else { throw writer.error ?? RecorderError.encodingFailed }
        if !sessionStarted {
            guard writer.startWriting() else { throw writer.error ?? RecorderError.encodingFailed }
            writer.startSession(atSourceTime: time)
            startTime = time
            sessionStarted = true
        }
        guard !lastTime.isValid || time > lastTime else { return false }
        try fillGap(before: time)
        guard videoInput.isReadyForMoreMediaData else { return false }
        guard adaptor.append(buffer, withPresentationTime: time) else { throw writer.error ?? RecorderError.encodingFailed }
        let started = !frameWritten
        frameWritten = true
        lastBuffer = buffer
        lastTime = time
        return started
    }

    func cancel() {
        if writer.status == .writing || writer.status == .unknown { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: url)
    }

    /// When the camera dropped frames, repeats the previous frame so the video does not stall.
    private func fillGap(before time: CMTime) throws {
        guard let lastBuffer, lastTime.isValid, time.timescale == lastTime.timescale else { return }
        let times = VideoGapFiller.fillTimes(
            last: lastTime.value,
            current: time.value,
            timescale: time.timescale,
            fps: fps
        )
        for ticks in times where videoInput.isReadyForMoreMediaData {
            let timestamp = CMTime(value: ticks, timescale: time.timescale)
            guard adaptor.append(lastBuffer, withPresentationTime: timestamp) else {
                throw writer.error ?? RecorderError.encodingFailed
            }
            // Backpressure may drop the next real frame. Never repeat an inserted timestamp.
            lastTime = timestamp
        }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        guard sessionStarted, writer.status == .writing,
              let audioInput, audioInput.isReadyForMoreMediaData,
              CMSampleBufferGetPresentationTimeStamp(sampleBuffer) >= startTime
        else { return }
        audioInput.append(sampleBuffer)
    }

    func finish(_ completion: @escaping (URL?, Error?) -> Void) {
        guard sessionStarted, frameWritten else {
            writer.cancelWriting()
            completion(nil, RecorderError.noFrames)
            return
        }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        let writer = writer
        let url = url
        writer.finishWriting {
            completion(writer.status == .completed ? url : nil, writer.error)
        }
    }
}
