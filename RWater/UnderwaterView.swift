import CameraCore
import SwiftUI
import UIKit

/// Large controls and a small set of looks; the same actions are available from the housing keys.
struct UnderwaterView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false
    @State private var showGallery = false
    @State private var focusPoint: CGPoint?
    @State private var shutterBlink = false

    private var cameraActive: Bool { scenePhase == .active && !showSettings && !showGallery }

    var body: some View {
        let engine = model.engine
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                viewfinder(engine: engine)
                    .frame(width: geo.size.width, height: min(geo.size.width * (engine.mode == .video ? 16 / 9 : 4 / 3), geo.size.height))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                VStack(spacing: 0) {
                    topBar(engine: engine)
                    Spacer(minLength: 0)
                    if engine.isPreparing || engine.isConfiguring {
                        Label(engine.isPreparing ? "STARTING" : "SWITCHING", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 13, weight: .bold))
                            .padding(10)
                            .background(Capsule().fill(.black.opacity(0.7)))
                    }
                    if let notice = engine.notice {
                        Text(notice)
                            .font(.system(size: 14, weight: .semibold))
                            .multilineTextAlignment(.center)
                            .padding(10)
                            .background(Capsule().fill(.black.opacity(0.7)))
                    }
                    controls(engine: engine)
                }
                if engine.access == .denied { accessDenied }
            }
        }
        .foregroundStyle(.white)
        .background {
            HousingKeyHost(active: cameraActive) { action, factor in
                engine.housingAction(action, factor: factor)
            }
        }
        .sheet(isPresented: $showSettings) { UnderwaterSettingsView() }
        .fullScreenCover(isPresented: $showGallery) { GalleryView() }
        .alert("RWater", isPresented: alertBinding) { Button("OK", role: .cancel) {} } message: {
            Text(model.alert ?? engine.message ?? "")
        }
        .environment(\.iconRotation, model.orientation.current.iconRotation)
        .onChange(of: model.orientation.current) { _, held in engine.deviceOrientation = held }
        .task {
            await activate()
            await model.prepareLooks()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await activate() }
            } else if phase == .background {
                engine.stop()
                model.syncVolumeShutter(active: false)
                model.orientation.stop()
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        .onChange(of: cameraActive) { _, active in
            model.syncVolumeShutter(active: active)
            UIApplication.shared.isIdleTimerDisabled = scenePhase == .active
        }
        .onChange(of: engine.isPreparing) { _, _ in
            model.syncVolumeShutter(active: cameraActive)
        }
        .onChange(of: model.housing.isConnected) { _, connected in
            engine.showNotice(connected ? "Housing connected" : "Housing disconnected")
        }
        .onChange(of: engine.isCapturing) { _, capturing in
            if capturing {
                shutterBlink = true
                withAnimation(.easeOut(duration: 0.2)) { shutterBlink = false }
            }
        }
    }

    private func activate() async {
        UIApplication.shared.isIdleTimerDisabled = true
        model.orientation.start()
        model.engine.deviceOrientation = model.orientation.current
        await model.engine.start()
        model.syncVolumeShutter(active: cameraActive)
    }

    private func viewfinder(engine: CameraEngine) -> some View {
        GeometryReader { geo in
            ZStack {
                ViewfinderLayerView(layer: engine.displayLayer)
                if engine.showsSwitchBlur {
                    Color.black.opacity(0.35).background(.ultraThinMaterial)
                }
                if model.settings.isGridEnabled { GridOverlay().allowsHitTesting(false) }
                if let focusPoint { FocusMarker().position(focusPoint).allowsHitTesting(false) }
                Color.black.opacity(shutterBlink ? 0.7 : 0).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { value in
                guard !engine.isPreparing, !engine.isConfiguring else { return }
                focusPoint = value.location
                engine.setManualFocus(nil)
                engine.focus(atNormalized: CGPoint(x: value.location.x / geo.size.width, y: value.location.y / geo.size.height))
            })
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.6).onEnded { _ in engine.toggleLock() })
        }
    }

    private func topBar(engine: CameraEngine) -> some View {
        HStack(spacing: 12) {
            icon("gearshape.fill") { showSettings = true }
                .disabled(engine.isRecording || engine.isCapturing || engine.isPreparing || engine.isConfiguring)
            Image(systemName: "keyboard")
                .foregroundStyle(model.housing.isConnected ? Theme.accent : .gray)
                .accessibilityLabel(model.housing.isConnected ? "Housing connected" : "Housing not connected")
            Spacer(minLength: 0)
            if engine.isRecording {
                Circle().fill(.red).frame(width: 10, height: 10)
                Text(Self.time(engine.recordingSeconds)).monospacedDigit()
            } else {
                Text(engine.mode == .photo ? "PHOTO" : "VIDEO")
            }
            Spacer(minLength: 0)
            if engine.manualFocus != nil { Text("MF").foregroundStyle(Theme.accent) }
            if engine.isAELocked { Text("AE-L").font(.caption.bold()).foregroundStyle(Theme.accent) }
            icon("photo.on.rectangle") { showGallery = true }
                .disabled(engine.isRecording || engine.isCapturing || engine.isPreparing || engine.isConfiguring)
        }
        .font(.system(size: 17, weight: .bold))
        .padding(.horizontal, 14)
        .frame(height: 52)
    }

    private func controls(engine: CameraEngine) -> some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.visiblePresets) { preset in
                        Button { model.selectPreset(preset.id) } label: {
                            Text(preset.name)
                                .font(.system(size: 15, weight: .bold))
                                .padding(.horizontal, 14)
                                .frame(height: 44)
                                .background(Capsule().fill(preset.id == model.settings.selectedPresetID ? Theme.accent : Theme.chrome))
                                .foregroundStyle(preset.id == model.settings.selectedPresetID ? .black : .white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }
            .disabled(engine.isRecording || engine.isCapturing)

            HStack(spacing: 4) {
                smallButton("−") { engine.setEV(max(engine.evBias - 1.0 / 3, -3)) }
                Text(String(format: "EV %+.1f", engine.evBias))
                    .frame(width: 60)
                    .onTapGesture { engine.setEV(0) }
                    .accessibilityLabel("Exposure compensation. Tap to reset")
                smallButton("+") { engine.setEV(min(engine.evBias + 1.0 / 3, 3)) }
                Spacer(minLength: 0)
                smallButton("−") { engine.housingAction(.zoomOut) }
                Text(String(format: "%.1f×", engine.absoluteZoom)).frame(width: 42)
                smallButton("+") { engine.housingAction(.zoomIn) }
            }
            .font(.system(size: 14, weight: .bold, design: .monospaced))
            .padding(.horizontal, 14)

            HStack(spacing: 12) {
                modeButton(.photo, engine: engine)
                Button { engine.shutterTapped() } label: {
                    ZStack {
                        Circle().strokeBorder(.white, lineWidth: 4).frame(width: 78, height: 78)
                        if engine.isRecording {
                            RoundedRectangle(cornerRadius: 7).fill(.red).frame(width: 32, height: 32)
                        } else {
                            Circle().fill(engine.mode == .video ? .red : .white).frame(width: 62, height: 62)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(engine.isCapturing || engine.phase == .startingRecording || engine.phase == .finishingRecording)
                .accessibilityLabel(engine.isRecording ? "Stop recording" : (engine.mode == .video ? "Record video" : "Take photo"))
                modeButton(.video, engine: engine)
            }
            .padding(.horizontal, 18)
            Text(engine.mode == .video
                 ? "\(model.settings.videoResolution.label) · \(model.settings.videoFPS) FPS · \(model.settings.videoBitrate.label)\(engine.appleLogActive ? (model.settings.instantGrade ? " · LOG + LUT" : " · FLAT LOG") : " · HEVC")"
                 : "\(model.settings.photoResolution == .mp12 ? "12 MP" : "MAX") · HEIC")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(Theme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

        }
        .padding(.vertical, 10)
        .background(LinearGradient(colors: [.black.opacity(0), .black.opacity(0.85)], startPoint: .top, endPoint: .bottom))
    }

    private func modeButton(_ mode: CaptureMode, engine: CameraEngine) -> some View {
        Button { engine.selectMode(mode) } label: {
            Text(mode == .photo ? "PHOTO" : "VIDEO")
                .font(.system(size: 16, weight: .heavy))
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(RoundedRectangle(cornerRadius: 10).fill(engine.mode == mode ? Theme.accent : Theme.chrome))
                .foregroundStyle(engine.mode == mode ? .black : .white)
        }
        .buttonStyle(.plain)
    }

    private func smallButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 23, weight: .semibold)).frame(width: 40, height: 44)
                .background(RoundedRectangle(cornerRadius: 9).fill(Theme.chrome))
        }
        .buttonStyle(.plain)
    }

    private func icon(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 22)).frame(width: 48, height: 48)
        }
        .buttonStyle(.plain)
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { model.alert != nil || model.engine.message != nil }, set: { shown in
            if !shown { model.alert = nil; model.engine.message = nil }
        })
    }

    private var accessDenied: some View {
        VStack(spacing: 18) {
            Text("Camera access is off").font(.title2.bold())
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        }
        .padding(24)
        .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 20))
    }

    private static func time(_ seconds: Double) -> String {
        let value = max(Int(seconds), 0)
        return String(format: "%02d:%02d", value / 60, value % 60)
    }
}
