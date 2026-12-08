import AVKit
import CameraCore
import CoreImage
import CoreVideo
import SwiftUI

/// Every edit starts from the camera original. Video grading is an explicit export choice.
struct UnderwaterEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recordID: UUID
    @State private var selectedID = UnderwaterProfile.originalPreset.id
    @State private var bakeVideoLUT = false
    @State private var showOriginal = false
    @State private var ready = false
    @State private var saving = false
    @State private var error: String?
    @State private var base: CVPixelBuffer?
    @State private var image: UIImage?
    @State private var player = AVPlayer()

    private var record: CaptureRecord? { model.captures.first { $0.id == recordID } }
    private var isVideo: Bool { record?.kind == .video }
    private var choices: [Preset] { [UnderwaterProfile.originalPreset] + model.visiblePresets }
    private var previewKey: String { "\(selectedID)|\(showOriginal)|\(ready)" }
    private var saveTitle: String {
        isVideo ? (bakeVideoLUT ? "Сохранить видео с LUT" : "Сохранить исходник") : "Сохранить копию"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Отмена") { dismiss() }.disabled(saving)
                Spacer()
                Text("Редактор").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button { showOriginal.toggle() } label: { Image(systemName: showOriginal ? "circle.lefthalf.filled" : "circle.righthalf.filled") }
                    .accessibilityLabel("Сравнить с оригиналом")
            }
            .font(.system(size: 16)).foregroundStyle(.white).padding(18)
            ZStack {
                Color.black
                if isVideo, ready {
                    VideoPlayer(player: player)
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else { ProgressView().tint(.white) }
                if saving {
                    Color.black.opacity(0.55)
                    VStack(spacing: 12) {
                        if let progress = model.videoProgress[recordID] {
                            ProgressView(value: progress).frame(width: 180).tint(Theme.accent)
                            Text("\(Int(progress * 100)) %").monospacedDigit()
                        } else { ProgressView().tint(.white) }
                    }.foregroundStyle(.white)
                }
            }
            Text(showOriginal ? "ОРИГИНАЛ" : (model.preset(id: selectedID)?.name.uppercased() ?? "ОРИГИНАЛ"))
                .font(.system(size: 11, weight: .semibold)).tracking(1).foregroundStyle(Theme.accent).padding(.vertical, 12)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(choices) { preset in
                        Button { Haptics.selection(); selectedID = preset.id; showOriginal = false } label: {
                            VStack(spacing: 7) {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(preset.id == UnderwaterProfile.originalPreset.id ? AnyShapeStyle(.white.opacity(0.12)) : AnyShapeStyle(Theme.gradient(preset.accentIndex)))
                                    .frame(width: 66, height: 66)
                                    .overlay { Image(systemName: preset.id == UnderwaterProfile.originalPreset.id ? "circle.slash" : "camera.filters").foregroundStyle(.white.opacity(0.8)) }
                                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selectedID == preset.id ? Theme.accent : .clear, lineWidth: 2) }
                                Text(preset.id == UnderwaterProfile.originalPreset.id ? "Оригинал" : preset.name)
                                    .font(.system(size: 11, weight: .medium)).foregroundStyle(selectedID == preset.id ? Theme.accent : .white)
                            }
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 18)
            }.disabled(saving)
            if isVideo {
                Toggle("Записать LUT в видео", isOn: $bakeVideoLUT)
                    .font(.system(size: 15)).tint(Theme.accent).padding(.horizontal, 20).padding(.top, 18).disabled(saving)
                Text(bakeVideoLUT ? "LUT будет применён к новой копии. Оригинал останется." : "LUT только в предпросмотре. Сохранится видео без обработки.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.top, 5)
            }
            Button { Task { await save() } } label: {
                Text(saveTitle).font(.system(size: 16, weight: .semibold)).frame(maxWidth: .infinity).frame(height: 50)
                    .foregroundStyle(.black).background(Theme.accent, in: RoundedRectangle(cornerRadius: 14))
            }.disabled(saving || !ready).padding(18)
        }
        .background(.black).preferredColorScheme(.dark)
        .task { await load() }
        .task(id: previewKey) { if ready { await renderPreview() } }
        .onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
        .alert("Редактор", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func load() async {
        guard let record else { return }
        // Legacy SDR clips may already contain a camera LUT. Do not silently apply it a second time.
        selectedID = isVideo && !record.logVideo && !model.fileExists(.processedVideo, for: record)
            ? UnderwaterProfile.originalPreset.id : record.presetID
        if model.preset(id: selectedID) == nil { selectedID = UnderwaterProfile.originalPreset.id }
        if !isVideo {
            guard let source = await model.redevelopSource(for: record) else { error = "Оригинал фото недоступен."; return }
            base = await Task.detached(priority: .userInitiated) {
                PhotoPipeline.previewBase(source: source, pushPull: 0, aspect: record.aspect, mirror: record.mirrored, scale: 0.3)
            }.value
        }
        ready = true
    }

    private func renderPreview() async {
        guard let record else { return }
        let id = showOriginal ? UnderwaterProfile.originalPreset.id : selectedID
        if isVideo {
            guard let look = await model.videoDevelopLook(presetID: id, grain: .off, halation: .off, log2: record.logVersion2, sourceIsLog: record.logVideo) else { return }
            do {
                let item = try await LogGradePreview.playerItem(url: model.url(.video, for: record), look: look, sourceIsLog: record.logVideo)
                guard !Task.isCancelled else { return }
                let position = player.currentTime()
                player.replaceCurrentItem(with: item)
                if position.isValid { await player.seek(to: position) }
                player.play()
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        } else {
            guard let base, let preset = model.preset(id: id) else { return }
            let look = await model.cameraLook(for: preset, slot: .photo)
            let rendered = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                let source = CIImage(cvPixelBuffer: base)
                guard let graded = MetalGrader.shared?.grade(image: source, look: look, context: PhotoPipeline.context) else { return nil }
                let oriented = PhotoPipeline.turned(graded, record.orientation)
                guard let cg = PhotoPipeline.context.createCGImage(oriented, from: oriented.extent) else { return nil }
                return UIImage(cgImage: cg)
            }.value
            if !Task.isCancelled { image = rendered }
        }
    }

    private func save() async {
        guard let record else { return }
        saving = true
        player.pause()
        defer { saving = false }
        if isVideo, !bakeVideoLUT {
            do {
                try await PhotoLibrarySaver.saveVideo(url: model.url(.video, for: record))
                dismiss()
            } catch { self.error = error.localizedDescription }
            return
        }
        let success: Bool
        if isVideo {
            success = await model.redevelopVideo(record, presetID: selectedID, grain: .off, halation: .off)
        } else {
            success = await model.redevelop(record, presetID: selectedID, pushPull: 0, texture: PhotoTexture(grain: .off, halation: .off), crossover: nil)
        }
        if success { dismiss() } else { error = model.alert ?? "Не удалось сохранить копию." }
    }
}
