import CameraCore
import SwiftUI

/// Only settings that affect the shot, recording quality, or focusing through the housing.
struct UnderwaterSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private var frameRates: [Int] {
        let width = model.settings.videoResolution.size.width
        return model.engine.frameRates[width] ?? [model.settings.videoFPS]
    }

    private var estimatedSize: Int {
        let size = model.settings.videoResolution.size
        let bitrate = model.settings.videoBitrate.bitsPerSecond(width: size.width, height: size.height, fps: model.settings.videoFPS)
        return Int((Double(bitrate) * 60 / 8 / 1_000_000).rounded())
    }

    var body: some View {
        let engine = model.engine
        NavigationStack {
            Form {
                Section {
                    Picker("Resolution", selection: Binding(
                        get: { model.settings.videoResolution },
                        set: { resolution in
                            model.updateSettings {
                                $0.videoResolution = resolution
                                $0.videoFPS = UnderwaterProfile.supportedFPS($0.videoFPS, available: engine.frameRates[resolution.size.width] ?? [30])
                            }
                        }
                    )) {
                        ForEach(VideoResolution.allCases.filter { engine.frameRates[$0.size.width]?.isEmpty != true }, id: \.self) {
                            Text($0.label).tag($0)
                        }
                    }
                    Picker("Frame rate", selection: model.binding(\.videoFPS)) {
                        ForEach(frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                    }
                    Picker("Bitrate (HEVC)", selection: model.binding(\.videoBitrate)) {
                        ForEach(VideoBitrate.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    HStack {
                        Text("Approx. per minute")
                        Spacer()
                        Text("\(estimatedSize) MB").foregroundStyle(.secondary)
                    }
                    Picker("Stabilization", selection: model.binding(\.videoStabilization)) {
                        Text("Off").tag(VideoStabilization.off)
                        Text("Standard").tag(VideoStabilization.standard)
                    }
                    Toggle("Apple Log", isOn: model.binding(\.appleLogVideo))
                    if model.settings.appleLogVideo {
                        Toggle("Save video with LUT", isOn: model.binding(\.instantGrade))
                    }
                } header: {
                    Text("Video")
                } footer: {
                    Text("Auto bitrate follows resolution and frame rate. Apple Log off gives faster switching. With Log on, turn off Save video with LUT to keep a flat original; the LUT still appears in the viewfinder. Exposure is automatic.")
                }

                Section {
                    Picker("Resolution", selection: model.binding(\.photoResolution)) {
                        Text("12 MP · fast").tag(PhotoResolution.mp12)
                        Text("Maximum available").tag(PhotoResolution.mp48)
                    }
                    Picker("Capture quality", selection: model.binding(\.photoCaptureQuality)) {
                        ForEach(PhotoCaptureQuality.allCases.filter { $0 != .speed || model.settings.photoResolution == .mp12 }, id: \.self) {
                            Text($0.label).tag($0)
                        }
                    }
                } header: {
                    Text("Photo · HEIC")
                } footer: {
                    Text("12 MP and 1080p give the fastest photo/video switching. Maximum resolution uses the largest photo supported by the selected camera, up to 48 MP, and takes longer. The selected LUT is saved into photos.")
                }

                Section("Focus & viewfinder") {
                    Toggle("Hold focus manually", isOn: Binding(
                        get: { engine.manualFocus != nil },
                        set: { engine.setManualFocus($0 ? 0.5 : nil) }
                    ))
                    if engine.manualFocus != nil {
                        HStack {
                            Image(systemName: "camera.macro")
                            Slider(value: Binding(get: { engine.manualFocus ?? 0.5 }, set: { engine.setManualFocus($0) }), in: 0 ... 1)
                            Image(systemName: "mountain.2")
                        }
                    }
                    Toggle("Grid", isOn: model.binding(\.isGridEnabled))
                }

                Section {
                    Label(model.housing.isConnected ? "Housing connected" : "Housing not connected", systemImage: "keyboard")
                } header: {
                    Text("Housing buttons")
                } footer: {
                    Text("Volume / Space: shutter. 1 / 2: zoom (hold to move). 4: photo, stopping video first. Return: video. 3: front/back. Pair the housing in iPhone Bluetooth settings. The screen stays awake while the camera is open.")
                }
            }
            .disabled(engine.isRecording || engine.isPreparing || engine.isConfiguring)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}
