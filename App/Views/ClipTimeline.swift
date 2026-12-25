import AVFoundation
import CameraCore
import SwiftUI

struct ClipTimeline: View {
    let url: URL
    let duration: Double
    let fps: Double
    @Binding var trim: VideoTrim
    let onGesture: (Bool) -> Void
    @State private var frames = [Int: UIImage]()
    @State private var origin: Double?
    private let count = 10

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = max(1, geo.size.width - 36)
                let left = width * CGFloat(trim.start)
                let right = width * CGFloat(trim.end)
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        ForEach(0..<count, id: \.self) { i in
                            Color(white: 0.18)
                                .overlay {
                                    if let frame = frames[i] {
                                        Image(uiImage: frame).resizable().scaledToFill()
                                    }
                                }.clipped()
                        }
                    }
                    .frame(width: width).offset(x: 18)
                    Color.black.opacity(0.65).frame(width: left).offset(x: 18)
                    Color.black.opacity(0.65).frame(width: width - right).offset(x: right + 18)
                    Rectangle().strokeBorder(Theme.accent, lineWidth: 2)
                        .frame(width: max(1, right - left)).offset(x: left + 18)
                    handle(start: true, width: width).offset(x: left)
                    handle(start: false, width: width).offset(x: right + 18)
                }
            }.frame(height: 58).coordinateSpace(name: "filmstrip")
            HStack(spacing: 4) {
                fineControl(start: true)
                Spacer(minLength: 0)
                fineControl(start: false)
            }
        }
        .task(id: duration) {
            guard duration > 0 else { return }
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 160, height: 160)
            for i in 0..<count {
                let t = (Double(i) + 0.5) * duration / Double(count)
                let result = try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 60000))
                guard !Task.isCancelled else { return }
                if let result { frames[i] = UIImage(cgImage: result.image) }
            }
        }
    }

    private func handle(start: Bool, width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4).fill(Theme.accent)
            .overlay { Capsule().fill(.black).frame(width: 3, height: 20) }
            .frame(width: 18)
            .contentShape(Rectangle().inset(by: -6))
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("filmstrip"))
                .onChanged { drag in
                    let initial = origin ?? (start ? trim.start : trim.end)
                    if origin == nil { origin = initial; onGesture(true) }
                    let fraction = initial + Double(drag.translation.width / width)
                    trim.move(start: start, to: duration * fraction, duration: duration, fps: fps)
                }
                .onEnded { _ in origin = nil; onGesture(false) })
    }

    private func fineControl(start: Bool) -> some View {
        let seconds = (start ? trim.start : trim.end) * duration
        return HStack(spacing: 1) {
            nudge(start, seconds, -1)
            VStack(spacing: 1) {
                Text(start ? "IN" : "OUT").font(.caption2).foregroundStyle(Theme.secondaryText)
                Text(String(format: "%.3f", seconds)).font(.caption.monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.65)
            }.frame(maxWidth: .infinity)
            nudge(start, seconds, 1)
        }
    }

    private func nudge(_ start: Bool, _ seconds: Double, _ direction: Double) -> some View {
        Button {
            onGesture(true)
            trim.move(start: start, to: seconds + direction / max(1, fps), duration: duration, fps: fps)
            onGesture(false)
        } label: {
            Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                .font(.caption.bold()).frame(width: 32, height: 40)
        }
        .accessibilityLabel((start ? "In" : "Out") + (direction < 0 ? " minus one frame" : " plus one frame"))
    }
}
