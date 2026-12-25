import AVFoundation
import CameraCore
import CoreVideo

/// Grades a recorded Apple Log video frame by frame with a look, as the viewfinder grades live frames, and
/// writes the result as a new file. The sound is copied across as it is. Runs in the background; the
/// grader is the app's own, so it does not share state with the viewfinder.
enum VideoRedeveloper {
    enum Failure: LocalizedError {
        case noVideo
        case cannotRead
        case cannotWrite
        case grading

        var errorDescription: String? {
            switch self {
            case .noVideo: "The video has no picture track."
            case .cannotRead: "The recorded video could not be read."
            case .cannotWrite: "The developed video could not be written."
            case .grading: "The video could not be graded on this device."
            }
        }
    }

    /// `progress` gets 0 to 1 as frames are written.
    static func develop(source: URL, output: URL, look: FilmLook, log: Bool, crop: PhotoCrop, trim: VideoTrim, muted: Bool = false, bitrate: VideoBitrate = .automatic, progress: @escaping @Sendable (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: output)
        guard let grader = MetalGrader.makeForBackground() else { throw Failure.grading }

        let asset = AVURLAsset(url: source)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let size = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        let duration = try await asset.load(.duration).seconds
        let rate = Double(try await video.load(.nominalFrameRate))
        let fps = max(1, Int(rate.rounded()))
        let audio = muted ? nil : try await asset.loadTracks(withMediaType: .audio).first
        let framing = VideoFraming(size: size, transform: transform, crop: crop)
        let width = framing.rect.width, height = framing.rect.height
        guard duration.isFinite, duration > 0 else { throw Failure.cannotRead }
        let bounds = trim.bounds(seconds: duration, fps: rate > 0 ? rate : 30)
        let length = bounds.upperBound - bounds.lowerBound

        let reader = try AVAssetReader(asset: asset)
        if trim != VideoTrim() {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: bounds.lowerBound, preferredTimescale: 60000),
                                           duration: CMTime(seconds: length, preferredTimescale: 60000))
        }
        // Log frames come out as 10-bit 4:2:0, the format the grader reads.
        let videoOutput = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: log ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw Failure.cannotRead }
        reader.add(videoOutput)
        var audioOutput: AVAssetReaderTrackOutput?
        if let audio {
            let output = AVAssetReaderTrackOutput(track: audio, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            guard reader.canAdd(output) else { throw Failure.cannotRead }
            reader.add(output)
            audioOutput = output
        }

        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate.bitsPerSecond(width: width, height: height, fps: fps)],
        ])
        videoInput.transform = framing.transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(videoInput) else { throw Failure.cannotWrite }
        writer.add(videoInput)
        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44_100,
                AVEncoderBitRateKey: 128_000,
            ])
            guard writer.canAdd(input) else { throw Failure.cannotWrite }
            writer.add(input)
            audioInput = input
        }

        guard reader.startReading() else { throw Failure.cannotRead }
        // The file's timeline starts where its first picture does.
        guard let first = videoOutput.copyNextSampleBuffer() else { throw Failure.cannotRead }
        let start = CMSampleBufferGetPresentationTimeStamp(first)
        guard writer.startWriting() else { throw Failure.cannotWrite }
        writer.startSession(atSourceTime: start)

        let queue = DispatchQueue(label: "rcamera.redevelop.video")
        let group = DispatchGroup()
        let grading = Grading(first: first)
        group.enter()
        if audioOutput != nil, audioInput != nil { group.enter() }
        else { grading.audioFinished = true }
        // All completion state lives on this serial queue. A writer failure can stop readiness callbacks,
        // so each track must also be completed by the failure monitor, exactly once.
        let finishVideo = {
            guard !grading.videoFinished else { return }
            grading.videoFinished = true
            if writer.status == .writing { videoInput.markAsFinished() }
            group.leave()
        }
        let finishAudio = {
            guard !grading.audioFinished else { return }
            grading.audioFinished = true
            if writer.status == .writing { audioInput?.markAsFinished() }
            group.leave()
        }
        let fail = { (error: Error) in
            if grading.error == nil { grading.error = error }
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            finishVideo()
            finishAudio()
        }
        videoInput.requestMediaDataWhenReady(on: queue) {
            guard !grading.videoFinished else { return }
            while videoInput.isReadyForMoreMediaData {
                guard let sample = grading.next(from: videoOutput) else {
                    if reader.status == .failed { fail(reader.error ?? Failure.cannotRead) }
                    else { finishVideo() }
                    return
                }
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                guard let source = CMSampleBufferGetImageBuffer(sample), let pool = adaptor.pixelBufferPool else {
                    fail(Failure.cannotRead)
                    return
                }
                var target: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target)
                guard let target, grader.grade(
                    source: source,
                    crop: framing.rect,
                    mirror: false,
                    look: look,
                    into: target
                ) else {
                    fail(Failure.grading)
                    return
                }
                guard adaptor.append(target, withPresentationTime: time) else {
                    fail(writer.error ?? Failure.cannotWrite)
                    return
                }
                if length > 0 {
                    progress(min(1, max(0, (time.seconds - start.seconds) / length)))
                }
            }
        }

        if let audioOutput, let audioInput {
            audioInput.requestMediaDataWhenReady(on: queue) {
                guard !grading.audioFinished else { return }
                while audioInput.isReadyForMoreMediaData {
                    guard let sample = audioOutput.copyNextSampleBuffer() else {
                        if reader.status == .failed { fail(reader.error ?? Failure.cannotRead) }
                        else { finishAudio() }
                        return
                    }
                    if CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), start) >= 0 {
                        guard audioInput.append(sample) else {
                            fail(writer.error ?? Failure.cannotWrite)
                            return
                        }
                    }
                }
            }
        }

        let failureMonitor = DispatchSource.makeTimerSource(queue: queue)
        failureMonitor.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        failureMonitor.setEventHandler {
            if writer.status == .failed || writer.status == .cancelled { fail(writer.error ?? Failure.cannotWrite) }
            else if reader.status == .failed { fail(reader.error ?? Failure.cannotRead) }
        }
        failureMonitor.resume()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: queue) {
                failureMonitor.cancel()
                if writer.status == .writing { writer.finishWriting { continuation.resume() } }
                else { continuation.resume() }
            }
        }

        if let error = grading.error { throw error }
        guard reader.status != .failed else { throw Failure.cannotRead }
        guard writer.status == .completed else { throw Failure.cannotWrite }
        progress(1)
    }

    /// The reader's first picture is taken before writing starts, so it is handed out first.
    private final class Grading: @unchecked Sendable {
        private var pending: CMSampleBuffer?
        var error: Error?
        var videoFinished = false
        var audioFinished = false

        init(first: CMSampleBuffer) {
            pending = first
        }

        func next(from output: AVAssetReaderTrackOutput) -> CMSampleBuffer? {
            if let pending {
                self.pending = nil
                return pending
            }
            return output.copyNextSampleBuffer()
        }
    }
}
