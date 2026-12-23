import CameraCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var showNewPreset = false
    @AppStorage(Haptics.key) private var haptics = true

    private func presetRow(_ preset: Preset) -> some View {
        NavigationLink {
            PresetEditorView(presetID: preset.id)
        } label: {
            HStack(spacing: 12) {
                PresetSwatch(preset: preset, corner: 7)
                    .frame(width: 52, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(preset.name)
                    Text(preset.isHidden ? "Hidden on the camera" : PresetCardStyle.subtitle(of: preset))
                        .font(.system(size: 12))
                        .foregroundStyle(preset.isCustom && !preset.isHidden ? Theme.accent.opacity(0.8) : Theme.secondaryText)
                }
                .opacity(preset.isHidden ? 0.5 : 1)
                if preset.isHidden {
                    Spacer()
                    Image(systemName: "eye.slash")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.secondaryText)
                }
            }
        }
    }

    /// "0.1.0 (build 57)": the build is the CI run number, so every IPA can be told apart.
    static var version: String {
        let info = Bundle.main.infoDictionary
        let marketing = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(marketing) (build \(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // One list in the camera's order: hold a row and drag to move it, or use Edit.
                    ForEach(model.presets) { preset in
                        presetRow(preset)
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                Button {
                                    withAnimation { model.setPresetHidden(!preset.isHidden, id: preset.id) }
                                } label: {
                                    Label(preset.isHidden ? "Show" : "Hide", systemImage: preset.isHidden ? "eye" : "eye.slash")
                                }
                                .tint(preset.isHidden ? .green : .gray)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: preset.isCustom) {
                                if preset.isCustom {
                                    Button(role: .destructive) {
                                        withAnimation { model.deletePreset(id: preset.id) }
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                    }
                    .onMove { source, destination in
                        withAnimation { model.movePresets(from: source, to: destination) }
                    }
                    Button {
                        showNewPreset = true
                    } label: {
                        Label("New preset", systemImage: "plus")
                    }
                } header: {
                    HStack {
                        Text("Presets")
                        Spacer()
                        EditButton()
                            .font(.system(size: 13, weight: .semibold))
                            .textCase(nil)
                    }
                } footer: {
                    Text("Hold a preset and drag it to change the order on the camera. Swipe right to hide a preset from the camera or show it again; swipe your own presets left to delete them. Built-in presets change only film speed, contrast curve, dynamic range and their card; make your own to change everything.")
                }

                Section {
                    Toggle("Grid", isOn: model.binding(\.isGridEnabled))
                    Toggle("Level", isOn: model.binding(\.isLevelEnabled))
                    Toggle("Mirror front camera", isOn: model.binding(\.mirrorFrontCamera))
                    Toggle("Capture RAW", isOn: model.binding(\.capturesRAW))
                    if model.settings.capturesRAW {
                        Picker("RAW format", selection: model.binding(\.rawFormat)) {
                            ForEach(RAWFormat.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                    NavigationLink("RAW storage") { RAWStorageView() }
                    Toggle("Save location", isOn: model.binding(\.savesLocation))
                    Toggle("Haptic feedback", isOn: $haptics)
                    Toggle("Volume buttons take photos", isOn: model.binding(\.volumeShutter))
                        .onChange(of: model.settings.volumeShutter) { _, on in
                            model.syncVolumeShutter(active: on)
                        }
                    Picker("Extra zoom stop", selection: model.binding(\.digitalZoomStop)) {
                        ForEach(DigitalZoomStop.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Toggle("Separate cameras", isOn: model.binding(\.separateCameras))
                    Toggle("Auto macro switching", isOn: model.binding(\.autoMacro))
                        .disabled(model.settings.separateCameras)
                } header: {
                    Text("Camera")
                } footer: {
                    Text("Lenses (0.5×, 1×, telephoto) are detected automatically. The extra stop is a crop of the main camera. Separate cameras runs each lens as a camera of its own instead of one combined camera: steadier, as nothing switches by itself, but lenses change by swapping cameras, without the smooth zoom. Auto macro switching lets the combined camera hop to the ultra wide for close subjects; off, lenses change only when you zoom. Bayer RAW and AutoMotion video also run one camera at a time.")
                }

                Section {
                    Picker("Resolution", selection: model.binding(\.videoResolution)) {
                        ForEach(VideoResolution.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Picker("Frame rate", selection: model.binding(\.videoFPS)) {
                        let rates = model.engine.frameRates[model.settings.videoResolution.size.width] ?? []
                        ForEach(rates.isEmpty ? [24, 30, 60] : rates, id: \.self) { Text("\($0) fps").tag($0) }
                    }
                    Picker("Stabilization", selection: model.binding(\.videoStabilization)) {
                        ForEach(VideoStabilization.allCases, id: \.self) { Text($0.label.capitalized).tag($0) }
                    }
                    Picker("HEVC bitrate", selection: model.binding(\.videoBitrate)) {
                        ForEach(VideoBitrate.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Picker("Capture profile", selection: model.binding(\.videoProfile)) {
                        Text("SDR").tag(AppSettings.VideoProfile.standard)
                        Text("Apple Log").tag(AppSettings.VideoProfile.log)
                        if CaptureSessionController.supportsAppleLog2 {
                            Text("Apple Log 2").tag(AppSettings.VideoProfile.log2)
                        }
                    }
                    Toggle("AutoMotion", isOn: model.binding(\.autoMotion))
                    if model.settings.appleLogVideo {
                        Picker("Save video", selection: model.binding(\.instantGrade)) {
                            Text("Flat Log").tag(false)
                            Text("With filter").tag(true)
                        }
                        Picker("Log exposure (ETTR)", selection: model.binding(\.logETTR)) {
                            ForEach(AppSettings.logETTRChoices, id: \.self) { value in
                                Text(value == 0 ? "Off" : String(format: "+%.1f EV", value)).tag(value)
                            }
                        }
                        .disabled(!model.settings.autoMotion)
                    }
                } header: {
                    Text("Video")
                } footer: {
                    Text("Flat Log keeps the original signal with the filter visible only in preview. With filter saves graded SDR. The active profile depends on the lens, resolution and frame rate. AutoMotion targets 180° and adjusts ISO first. ETTR protects highlights by reducing the extra exposure. Physical lens switches during Log recording are cuts.")
                }
                .disabled(model.engine.isRecording)

                Section {} footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Camera RAW files are kept for \(CaptureStore.rawRetentionDays) days. Imported RAW files stay until you remove them.")
                        Text("RCamera \(Self.version)").font(.system(size: 12, design: .monospaced))
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .sheet(isPresented: $showNewPreset) {
                NewPresetSheet(base: nil) { _ in }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}

/// The RAW files the app keeps (30 days, then they go by themselves): what each takes, and a way to clear them.
/// The photos stay; a photo without its RAW is redeveloped from the camera image.
struct RAWStorageView: View {
    @Environment(AppModel.self) private var model
    @State private var files: [CaptureStore.RAWFile] = []
    @State private var confirmClear = false

    private var total: Int64 { files.reduce(0) { $0 + $1.bytes } }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("RAW files")
                    Spacer()
                    Text("\(files.count) · \(Self.size(total))").foregroundStyle(Theme.secondaryText)
                }
                Button("Delete all RAW", role: .destructive) { confirmClear = true }
                    .disabled(files.isEmpty)
            } footer: {
                Text("Camera RAW expires after \(CaptureStore.rawRetentionDays) days. Imported RAW stays until removed. Deleting RAW keeps the rendered photo.")
            }
            if !files.isEmpty {
                Section("Files") {
                    ForEach(files) { file in
                        HStack(spacing: 12) {
                            if let record = model.captures.first(where: { $0.id == file.id }) {
                                CaptureThumbnail(record: record)
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(CaptureViewer.dateText(file.date))
                                if let record = model.captures.first(where: { $0.id == file.id }) {
                                    Text(record.importedRAWExtension == nil ? "\(max(model.daysUntilRAWExpires(record), 0)) days left" : "Imported original")
                                        .font(.system(size: 12))
                                        .foregroundStyle(Theme.secondaryText)
                                }
                            }
                            Spacer()
                            Text(Self.size(file.bytes)).foregroundStyle(Theme.secondaryText)
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                model.removeRAW(ids: [file.id])
                                files = model.rawFiles()
                            } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                }
            }
        }
        .navigationTitle("RAW storage")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { files = model.rawFiles() }
        .confirmationDialog("Delete all RAW files?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Delete \(Self.size(total))", role: .destructive) {
                model.removeRAW()
                files = model.rawFiles()
            }
        }
    }
}
