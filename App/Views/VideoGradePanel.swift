import CameraCore
import SwiftUI

struct VideoEditPreview: View {
    @Environment(AppModel.self) private var model
    let record: CaptureRecord
    let edit: PhotoEdit
    @Binding var duration: Double
    @Binding var fps: Double
    @StateObject private var clip = ClipPreview()
    @State private var previews = PreviewQueue()

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let image = clip.image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else if !clip.failed {
                    ProgressView()
                }
                if clip.failed {
                    Text("Could not preview this clip.").padding().background(.ultraThinMaterial, in: Capsule())
                }
                if let progress = model.videoProgress[record.id] {
                    VStack(spacing: 8) {
                        ProgressView(value: progress).tint(Theme.accent)
                        Text("Rendering \(Int(progress * 100))%").monospacedDigit()
                    }
                    .padding().frame(width: 210).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { clip.toggle() }
            HStack(spacing: 10) {
                Button(action: clip.toggle) {
                    Image(systemName: clip.playing ? "pause.fill" : "play.fill")
                        .frame(width: 36, height: 40)
                }.accessibilityLabel(clip.playing ? "Pause" : "Play")
                Button { clip.looping.toggle() } label: {
                    Image(systemName: "repeat").foregroundStyle(clip.looping ? Theme.accent : Theme.secondaryText)
                        .frame(width: 32, height: 40)
                }.accessibilityLabel("Loop selection")
                Slider(value: Binding(get: { clip.position }, set: { seconds in
                    clip.pause()
                    clip.seek(seconds)
                }), in: 0...max(duration, 0.001))
                Text(String(format: "%.1fs", clip.position)).font(.caption.monospacedDigit())
            }
            .padding(.horizontal, 12).tint(Theme.accent).disabled(duration <= 0)
        }
        .task(id: edit.videoInput.isLog) {
            let seconds = await clip.open(url: model.url(.video, for: record), log: edit.videoInput.isLog)
            if !Task.isCancelled { duration = seconds; fps = clip.fps }
        }
        .onChange(of: edit, initial: true) { _, snapshot in
            previews.submit {
                guard let look = await model.videoDevelopLook(edit: snapshot), !Task.isCancelled else { return }
                clip.update(look: look, edit: snapshot)
            }
        }
        .onChange(of: model.videoProgress[record.id] != nil) { _, saving in
            if saving { clip.pause() }
        }
        .onDisappear {
            previews.cancel()
            clip.close()
        }
    }
}
