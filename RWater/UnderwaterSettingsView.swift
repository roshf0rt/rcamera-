import CameraCore
import SwiftUI

struct UnderwaterSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    private var frameRates: [Int] { model.engine.frameRates[model.settings.videoResolution.size.width] ?? [model.settings.videoFPS] }
    private var estimatedSize: Int {
        let size = model.settings.videoResolution.size
        return Int(Double(model.settings.videoBitrate.bitsPerSecond(width: size.width, height: size.height, fps: model.settings.videoFPS)) * 60 / 8 / 1_000_000)
    }

    var body: some View {
        let engine = model.engine
        NavigationStack {
            Form {
                Section {
                    Picker("Разрешение", selection: Binding(get: { model.settings.videoResolution }, set: { resolution in
                        model.updateSettings {
                            $0.videoResolution = resolution
                            $0.videoFPS = UnderwaterProfile.supportedFPS($0.videoFPS, available: engine.frameRates[resolution.size.width] ?? [30])
                        }
                    })) {
                        ForEach(VideoResolution.allCases.filter { engine.frameRates[$0.size.width]?.isEmpty != true }, id: \.self) { Text($0.label).tag($0) }
                    }
                    Picker("Частота кадров", selection: model.binding(\.videoFPS)) {
                        ForEach(frameRates, id: \.self) { Text("\($0) кадр/с").tag($0) }
                    }
                    Picker("Битрейт HEVC", selection: model.binding(\.videoBitrate)) {
                        ForEach(VideoBitrate.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    LabeledContent("Примерно за минуту", value: "\(estimatedSize) МБ")
                    Picker("Стабилизация", selection: model.binding(\.videoStabilization)) {
                        Text("Выкл.").tag(VideoStabilization.off)
                        Text("Стандартная").tag(VideoStabilization.standard)
                        Text("Cinematic").tag(VideoStabilization.cinematic)
                    }
                    Toggle("Apple Log", isOn: model.binding(\.appleLogVideo))
                } header: { Text("Видео") } footer: {
                    Text("Видоискатель показывает Natural в Rec.709. В файл сохраняется оригинал: SDR или Apple Log. LUT применяется при сохранении копии в редакторе. Cinematic обрезает кадр и добавляет задержку; если формат его не поддерживает, применяется стандартная стабилизация или отключается.")
                }
                Section {
                    Picker("Разрешение", selection: Binding(get: {
                        engine.availablePhotoResolutions.contains(model.settings.photoResolution) ? model.settings.photoResolution : .mp12
                    }, set: { value in model.updateSettings { $0.photoResolution = value } })) {
                        ForEach(engine.availablePhotoResolutions, id: \.self) { Text($0.label).tag($0) }
                    }
                } header: { Text("Фото · HEIC") } footer: {
                    Text("Родной HEIC iPhone с приоритетом качества, без повторного сжатия и LUT. 12 МП снимаются быстрее; 48 МП доступны на поддерживаемой камере.")
                }
                Section("Фокус и видоискатель") {
                    Toggle("Ручной фокус", isOn: Binding(get: { engine.manualFocus != nil }, set: { engine.setManualFocus($0 ? 0.5 : nil) }))
                        .disabled(!engine.supportsManualFocus)
                    if engine.manualFocus != nil {
                        HStack {
                            Image(systemName: "camera.macro")
                            Slider(value: Binding(get: { engine.manualFocus ?? 0.5 }, set: { engine.setManualFocus($0) }), in: 0 ... 1)
                            Image(systemName: "mountain.2")
                        }
                    }
                    Toggle("Сетка", isOn: model.binding(\.isGridEnabled))
                }
                Section {
                    Label(model.housing.isConnected ? "Бокс подключён" : "Бокс не подключён", systemImage: "dot.radiowaves.left.and.right")
                } header: { Text("Кнопки бокса") } footer: {
                    Text("Громкость / Space — затвор. 1 / 2 — плавный зум при удержании. 4 — фото, Return — видео, 3 — смена камеры. Непрерывный автофокус и автоэкспозиция включены по умолчанию.")
                }
            }
            .disabled(engine.isRecording || engine.isPreparing || engine.isConfiguring)
            .navigationTitle("Настройки").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }.preferredColorScheme(.dark).tint(Theme.accent)
    }
}
