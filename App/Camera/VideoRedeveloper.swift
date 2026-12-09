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
    static func develop(source: URL, output: URL, look: FilmLook, sourceIsLog: Bool = true, bitrate: VideoBitrate = .automatic, progress: @escaping @Sendable (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: output)
        guard let grader = MetalGrader.makeForBackground() else { throw Failure.grading }

        let asset = AVURLAsset(url: source)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noVideo }
        let size = try await video.load(.naturalSize)
        let transform = try await video.load(.preferredTransform)
        let duration = try await asset.load(.duration).seconds
        let fps = max(1, Int((try await video.load(.nominalFrameRate)).rounded()))
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let width = Int(size.width), height = Int(size.height)
        #if RWATER
        let audioFormats = try await audio?.load(.formatDescriptions) ?? []
        let audioHint = audioFormats.count == 1
            ? audioFormats.first(where: { CMFormatDescriptionGetMediaSubType($0) == kAudioFormatMPEG4AAC })
            : nil
        #else
        let audioHint: CMFormatDescription? = nil
        #endif

        let reader = try AVAssetReader(asset: asset)
        // Log frames come out as 10-bit 4:2:0, the format the grader reads.
        let videoOutput = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: sourceIsLog ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
        ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw Failure.cannotRead }
        reader.add(videoOutput)
        var audioOutput: AVAssetReaderTrackOutput?
        if let audio {
            let output = AVAssetReaderTrackOutput(track: audio, outputSettings: audioHint == nil ? [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ] : nil)
            #if RWATER
            output.alwaysCopiesSampleData = false
            #endif
            if reader.canAdd(output) {
                reader.add(output)
                audioOutput = output
            }
        }

        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate.bitsPerSecond(width: width, height: height, fps: fps)],
        ])
        videoInput.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        guard writer.canAdd(videoInput) else { throw Failure.cannotWrite }
        writer.add(videoInput)
        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioHint == nil ? [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 44_100,
                AVEncoderBitRateKey: 128_000,
            ] : nil, sourceFormatHint: audioHint)
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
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
                    crop: CropRect(x: 0, y: 0, width: width, height: height),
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
                if duration > 0 {
                    #if RWATER
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - grading.lastProgressTime >= 0.1 {
                        grading.lastProgressTime = now
                        progress(min(1, max(0, (time.seconds - start.seconds) / duration)))
                    }
                    #else
                    progress(min(1, max(0, (time.seconds - start.seconds) / duration)))
                    #endif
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
        #if RWATER
        var lastProgressTime = 0.0
        #endif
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
