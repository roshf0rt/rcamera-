import AVKit
import CameraCore
import SwiftUI

/// The player always reads the original. Colour changes replace the look shared with
/// the compositor. Only a framing change needs a different composition size.
struct VideoEditPreview: View {
    @Environment(AppModel.self) private var model
    let record: CaptureRecord
    let edit: PhotoEdit
    @Binding var duration: Double
    @State private var player = AVPlayer()
    @State private var playback = PlaybackLook(.identity)
    @State private var previews = PreviewQueue()
    @State private var framing: PhotoCrop?
    @State private var previousTrim: VideoTrim?
    @State private var fps = 30.0
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black
            VideoPlayer(player: player)
            if failed {
                Text("Could not preview this clip.").padding().background(.ultraThinMaterial, in: Capsule())
            } else if framing == nil {
                ProgressView()
            }
            if let progress = model.videoProgress[record.id] {
                VStack(spacing: 8) {
                    ProgressView(value: progress).tint(Theme.accent)
                    Text("Rendering \(Int(progress * 100))%").monospacedDigit()
                }
                .padding().frame(width: 210).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .onChange(of: edit, initial: true) { _, snapshot in
            previews.submit { await update(snapshot) }
        }
        .onChange(of: model.videoProgress[record.id] != nil) { _, saving in
            if saving { player.pause() }
        }
        .onDisappear {
            previews.cancel()
            player.pause()
        }
    }

    private func update(_ snapshot: PhotoEdit) async {
        guard let look = await model.videoDevelopLook(record, edit: snapshot), !Task.isCancelled else { return }
        playback.update(look)
        let reload = framing != snapshot.crop
        let now = player.currentTime().seconds
        let wasPlaying = player.rate != 0
        let first = framing == nil
        if reload {
            do {
                let item = try await LogGradePreview.playerItem(url: model.url(.video, for: record),
                                                               look: playback, log: record.logVideo, crop: snapshot.crop)
                let seconds = try await item.asset.load(.duration).seconds
                guard !Task.isCancelled else { return }
                guard seconds.isFinite, seconds > 0 else { throw LogGradePreviewError.noFrame }
                duration = seconds
                fps = 1 / max(item.videoComposition?.frameDuration.seconds ?? 1 / 30, 0.001)
                player.replaceCurrentItem(with: item)
                framing = snapshot.crop
                failed = false
            } catch {
                if !Task.isCancelled { failed = true }
                return
            }
        }
        guard let item = player.currentItem else { return }
        let bounds = snapshot.trim.bounds(seconds: duration, fps: fps)
        let trimChanged = previousTrim != snapshot.trim
        var position = now.isFinite ? now : bounds.lowerBound
        if trimChanged || reload {
            item.reversePlaybackEndTime = CMTime(seconds: bounds.lowerBound, preferredTimescale: 60000)
            item.forwardPlaybackEndTime = CMTime(seconds: bounds.upperBound, preferredTimescale: 60000)
            if previousTrim?.start != snapshot.trim.start {
                position = bounds.lowerBound
            } else if previousTrim?.end != snapshot.trim.end {
                position = max(bounds.lowerBound, bounds.upperBound - 1 / fps)
            }
            if !bounds.contains(position) { position = bounds.lowerBound }
            previousTrim = snapshot.trim
        } else if !wasPlaying, let composition = item.videoComposition {
            // Invalidate the player's cached frame even if the playhead has not moved.
            item.videoComposition = composition.mutableCopy() as? AVVideoComposition
        }
        if reload || trimChanged || !wasPlaying {
            await player.seek(to: CMTime(seconds: position, preferredTimescale: 60000),
                              toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled else { return }
            if first || wasPlaying { player.play() }
        }
    }
}
