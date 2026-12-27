import AVFoundation
import CameraCore
import CoreImage
import UIKit

extension VideoFraming {
    init(size: CGSize, transform: CGAffineTransform, crop: PhotoCrop) {
        let turns = Int((atan2(transform.b, transform.a) / (.pi / 2)).rounded())
        self.init(width: Int(size.width), height: Int(size.height), sourceTurns: turns, crop: crop)
    }

    var transform: CGAffineTransform {
        let w = CGFloat(rect.width), h = CGFloat(rect.height)
        switch turns {
        case 1: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        case 2: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 3: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        default: return .identity
        }
    }
}

/// One frame at a time, never on the main thread. The exporter uses the same
/// crop and shader at full resolution. The player supplies ungraded frames.
private actor ClipRenderer {
    private var grader: MetalGrader?
    private var buffer: CVPixelBuffer?
    private let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!

    func render(_ source: PreviewFrame, look: FilmLook, framing: VideoFraming) -> UIImage? {
        autoreleasepool {
            if grader == nil { grader = MetalGrader.makeForBackground() }
            let rect = framing.rect
            let scale = min(1, 1440.0 / Double(max(rect.width, rect.height)))
            let w = max(2, Int(Double(rect.width) * scale) & ~1)
            let h = max(2, Int(Double(rect.height) * scale) & ~1)
            if buffer.map({ CVPixelBufferGetWidth($0) != w || CVPixelBufferGetHeight($0) != h }) ?? true {
                buffer = MetalGrader.makePixelBuffer(width: w, height: h)
            }
            guard let grader, let buffer,
                  grader.grade(source: source.buffer, crop: rect, mirror: false, look: look,
                               into: buffer, previewScale: true) else { return nil }
            let image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
            guard let cg = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space) else { return nil }
            let turns: [UIImage.Orientation] = [.up, .right, .down, .left]
            return UIImage(cgImage: cg, scale: 1, orientation: turns[framing.turns])
        }
    }
}

/// AVPlayer owns the audio clock and decoding. Only Metal output is shown.
/// Holding on to one decoded source also lets sliders redraw a paused frame.
@MainActor
final class ClipPreview: NSObject, ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var position = 0.0
    @Published private(set) var playing = false
    @Published private(set) var failed = false

    private let player = AVPlayer()
    private let renderer = ClipRenderer()
    private var output: AVPlayerItemVideoOutput?
    private var link: CADisplayLink?
    private var frame: PreviewFrame?
    private var look: FilmLook?
    private var sourceIsLog = false
    private var lookIsLog = false
    private var resume: (position: Double, playing: Bool)?
    private var crop = PhotoCrop()
    private var trim = VideoTrim()
    private var duration = 0.0
    private(set) var fps = 30.0
    @Published var looping = false
    private var sourceTurns = 0
    private var dirty = false
    private var drawing = false
    private var seeking = false
    private var seekID = 0
    private var generation = 0
    private var bounds: ClosedRange<Double> { trim.bounds(seconds: duration, fps: fps) }

    func open(url: URL, log: Bool) async -> Double {
        if duration > 0 { resume = (position, playing) }
        close()
        sourceIsLog = log
        let current = generation
        failed = false
        let asset = AVURLAsset(url: url)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let seconds = try await asset.load(.duration).seconds
            let transform = try await track.load(.preferredTransform)
            let rate = try await track.load(.nominalFrameRate)
            guard current == generation, !Task.isCancelled else { return 0 }
            guard seconds.isFinite, seconds > 0 else { throw CocoaError(.fileReadCorruptFile) }
            duration = seconds
            fps = rate > 0 ? Double(rate) : 30
            sourceTurns = Int((atan2(transform.b, transform.a) / (.pi / 2)).rounded())
            let item = AVPlayerItem(asset: asset)
            let tap = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: log ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ])
            tap.suppressesPlayerRendering = true
            item.add(tap)
            output = tap
            player.replaceCurrentItem(with: item)
            let clock = CADisplayLink(target: self, selector: #selector(tick))
            clock.preferredFramesPerSecond = 30
            clock.add(to: .main, forMode: .common)
            link = clock
            applyBounds()
            seek(resume?.position ?? bounds.lowerBound)
            if resume?.playing ?? true { play() }
            resume = nil
            return seconds
        } catch {
            if current == generation && !Task.isCancelled { failed = true }
            return 0
        }
    }

    func update(look: FilmLook, edit: PhotoEdit) {
        player.isMuted = edit.disabled.contains(.audio)
        lookIsLog = edit.videoInput.isLog
        self.look = look
        crop = edit.crop
        dirty = true
        if trim != edit.trim {
            let startChanged = trim.start != edit.trim.start
            trim = edit.trim
            if duration > 0 {
                applyBounds()
                pause()
                seek(startChanged ? bounds.lowerBound : bounds.upperBound - 1 / fps)
            }
        }
        draw()
    }

    private func applyBounds() {
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: bounds.upperBound, preferredTimescale: 60000)
    }

    func toggle() {
        if playing { pause() }
        else {
            if position >= bounds.upperBound - 1 / fps { seek(bounds.lowerBound) }
            play()
        }
    }

    private func play() {
        playing = true
        player.play()
    }

    func pause() {
        playing = false
        player.pause()
    }

    func seek(_ seconds: Double) {
        guard duration > 0 else { return }
        position = max(bounds.lowerBound, min(seconds, bounds.upperBound - 0.5 / fps))
        seekID += 1
        let id = seekID
        seeking = true
        let time = CMTime(seconds: position, preferredTimescale: 60000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekID == id else { return }
                self.seeking = false
            }
        }
    }

    @objc private func tick() {
        guard let output, !seeking else { return }
        if player.currentItem?.status == .failed {
            failed = true
            pause()
            return
        }
        let time = player.currentTime()
        guard time.isNumeric else { return }
        if playing {
            if time.seconds >= bounds.upperBound - 0.001 ||
               (player.timeControlStatus == .paused && time.seconds >= bounds.upperBound - 1 / fps) {
                if looping {
                    seek(bounds.lowerBound)
                    play()
                    return
                }
                pause()
                position = bounds.upperBound
            } else if abs(position - time.seconds) > 0.05 {
                position = time.seconds
            }
        }
        if !drawing, output.hasNewPixelBuffer(forItemTime: time),
           let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
            frame = PreviewFrame(buffer)
            dirty = true
        }
        draw()
    }

    private func draw() {
        guard dirty, !drawing, sourceIsLog == lookIsLog, let frame, let look else { return }
        dirty = false
        drawing = true
        let current = generation
        let framing = VideoFraming(width: CVPixelBufferGetWidth(frame.buffer), height: CVPixelBufferGetHeight(frame.buffer),
                                   sourceTurns: sourceTurns, crop: crop)
        Task {
            let result = await renderer.render(frame, look: look, framing: framing)
            guard generation == current else { return }
            drawing = false
            failed = result == nil
            if let result { image = result }
            // A slider may have moved during rendering, even with no new decoded frame.
            if !playing { draw() }
        }
    }

    func close() {
        generation += 1
        seekID += 1
        link?.invalidate()
        link = nil
        pause()
        player.replaceCurrentItem(with: nil)
        output = nil
        image = nil
        frame = nil
        duration = 0
        drawing = false
        seeking = false
    }
}
