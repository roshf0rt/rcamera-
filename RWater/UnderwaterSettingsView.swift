import CameraCore
import SwiftUI

struct UnderwaterSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    private var frameRates: [Int] {
        let settings = model.settings
        let openGate = settings.appleLogVideo ? model.engine.openGateLogFrameRates : model.engine.openGateFrameRates
        let available = settings.videoOpenGate ? openGate : model.engine.frameRates[settings.videoResolution.size.width] ?? []
        return Set(available + [settings.videoFPS]).sorted()
    }
    private var estimatedSize: Int {
        let size = model.settings.videoOpenGate ? (width: 4032, height: 3024) : model.settings.videoResolution.size
        return Int(Double(model.settings.videoBitrate.bitsPerSecond(width: size.width, height: size.height, fps: model.settings.videoFPS)) * 60 / 8 / 1_000_000)
    }

    var body: some View {
        let engine = model.engine
        NavigationStack {
            Form {
                Section {
                    Toggle("Open Gate · 4:3", isOn: Binding(get: { model.settings.videoOpenGate }, set: { enabled in
                        let width = model.settings.videoResolution.size.width
                        let openGate = model.settings.appleLogVideo ? engine.openGateLogFrameRates : engine.openGateFrameRates
                        let rates = enabled ? openGate : engine.frameRates[width] ?? []
                        model.updateSettings {
                            $0.videoOpenGate = enabled
                            if !rates.isEmpty { $0.videoFPS = UnderwaterProfile.supportedFPS($0.videoFPS, available: rates) }
                        }
                    }))
                    .disabled(engine.openGateFrameRates.isEmpty && !model.settings.videoOpenGate)
                    if model.settings.videoOpenGate {
                        LabeledContent("Кадр", value: "Полная высота сенсора")
                        if model.settings.appleLogVideo, engine.openGateLogFrameRates.isEmpty {
                            Text("На этой камере нет нативного Log Open Gate. Запись в этом режиме недоступна.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                    Picker("Разрешение", selection: Binding(get: { model.settings.videoResolution }, set: { resolution in
                        model.updateSettings {
                            $0.videoResolution = resolution
                            $0.videoFPS = UnderwaterProfile.supportedFPS($0.videoFPS, available: engine.frameRates[resolution.size.width] ?? [30])
                        }
                    })) {
                        ForEach(VideoResolution.allCases.filter { engine.frameRates[$0.size.width]?.isEmpty != true }, id: \.self) { Text($0.label).tag($0) }
                    }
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
                    }.disabled(model.settings.videoOpenGate)
                    Toggle("Apple Log", isOn: Binding(get: { model.settings.appleLogVideo }, set: { enabled in
                        let rates = enabled ? engine.openGateLogFrameRates : engine.openGateFrameRates
                        model.updateSettings {
                            $0.appleLogVideo = enabled
                            if $0.videoOpenGate, !rates.isEmpty {
                                $0.videoFPS = UnderwaterProfile.supportedFPS($0.videoFPS, available: rates)
                            }
                        }
                    }))
                } header: { Text("Видео") } footer: {
                    Text(model.settings.videoOpenGate
                        ? "Стабилизация выключена, чтобы сохранить весь кадр. Доступность Apple Log и Log 2 зависит от камеры и частоты кадров."
                        : "В SDR видоискатель показывает прямой поток камеры. В Apple Log виден Natural, а в файл пишется исходный Log.")
                }
                Section {
                    UnderwaterPhotoFormatPicker()
                    if UnderwaterPhotoFormat(settings: model.settings) != .bayer {
                        UnderwaterPhotoResolutionPicker()
                    }
                    if !model.settings.capturesRAW {
                        if model.settings.photoResolution == .mp12 {
                            UnderwaterPhotoQualityPicker(selection: model.binding(\.photoCaptureQuality))
                        }
                    }
                } header: { Text("Фото") } footer: {
                    Text(photoFormatDescription)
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
                    Toggle("Предупреждение RGB", isOn: model.binding(\.underwaterClipping))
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

    private var photoFormatDescription: String {
        switch UnderwaterPhotoFormat(settings: model.settings) {
        case .heif: "Поддерживаемые камеры сохраняют финальный HEIF 24 МП через «Фото». RWater сразу показывает предпросмотр."
        case .bayer: "Один кадр с сенсора в DNG 12 МП. В редакторе доступны проявка RAW и парное фото камеры."
        case .proRAW: "DNG с обработкой Apple на поддерживаемых объективах. Парное фото и проявки RAW доступны в редакторе."
        }
    }
}

struct UnderwaterPhotoFormatPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Picker("Формат", selection: Binding(
            get: { UnderwaterPhotoFormat(settings: model.settings) },
            set: { format in model.updateSettings { format.select(in: &$0) } }
        )) {
            ForEach(UnderwaterPhotoFormat.allCases, id: \.self) { format in
                Text(format == .bayer ? "Bayer RAW · 12 МП" : format.label).tag(format)
            }
        }
    }
}

struct UnderwaterPhotoResolutionPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let current = UnderwaterProfile.photoResolution(for: model.settings)
        let available = model.engine.availablePhotoResolutions
        Picker("Разрешение", selection: Binding(
            get: { UnderwaterProfile.photoResolution(for: model.settings) },
            set: { resolution in model.updateSettings { $0.photoResolution = resolution } }
        )) {
            ForEach(PhotoResolution.allCases.filter {
                (!model.settings.capturesRAW || $0 != .mp24) && (available.contains($0) || $0 == current)
            }, id: \.self) { resolution in
                Text(available.contains(resolution) ? resolution.label : "\(resolution.label) · недоступно").tag(resolution)
            }
        }
    }
}

struct UnderwaterPhotoQualityPicker: View {
    @Binding var selection: PhotoCaptureQuality

    var body: some View {
        Picker("Приоритет съёмки", selection: $selection) {
            Text("Скорость").tag(PhotoCaptureQuality.speed)
            Text("Баланс").tag(PhotoCaptureQuality.balanced)
            Text("Качество").tag(PhotoCaptureQuality.quality)
        }
    }
}
