import CameraCore
import SwiftUI
import UIKit

/// Camera chrome stays separate from the photo/video pixels and from the editor's LUT choice.
struct UnderwaterView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSettings = false
    @State private var showGallery = false
    @State private var showExposure = false
    @State private var showZoom = false
    @State private var focusPoint: CGPoint?
    @State private var pinchStart: Double?
    @State private var blink = false
    @Namespace private var modeSelection

    private var active: Bool { scenePhase == .active && !showSettings && !showGallery }
    private var busy: Bool { model.engine.isPreparing || model.engine.isConfiguring }

    var body: some View {
        let engine = model.engine
        cameraSurface(engine: engine)
        .background(.black)
        .foregroundStyle(.white)
        .statusBarHidden()
        .background {
            HousingKeyHost(active: active) { action, factor in engine.housingAction(action, factor: factor) }
        }
        .sheet(isPresented: $showSettings) { UnderwaterSettingsView() }
        .fullScreenCover(isPresented: $showGallery) { GalleryView() }
        .alert("RWater", isPresented: alertBinding) { Button("OK", role: .cancel) {} } message: { Text(model.alert ?? engine.message ?? "") }
        .environment(\.iconRotation, model.orientation.current.iconRotation)
        .onChange(of: model.orientation.current) { _, held in engine.deviceOrientation = held }
        .task { await activate() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !showGallery { Task { await activate() } }
            else if phase == .background {
                engine.stop(); model.syncVolumeShutter(active: false); model.orientation.stop()
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        .onChange(of: active) { _, value in model.syncVolumeShutter(active: value) }
        .onChange(of: engine.isPreparing) { _, _ in model.syncVolumeShutter(active: active) }
        .onChange(of: showGallery) { _, shown in
            if shown { engine.stop() } else { Task { await activate() } }
        }
        .onChange(of: engine.isCapturing) { _, capturing in
            if capturing { blink = true; withAnimation(.easeOut(duration: 0.18)) { blink = false } }
        }
        .onChange(of: engine.mode) { _, _ in
            withAnimation(.easeOut(duration: 0.16)) {
                showExposure = false
                showZoom = false
            }
        }
        .task(id: focusPoint.map { "\($0.x)|\($0.y)" }) {
            guard focusPoint != nil else { return }
            try? await Task.sleep(for: .seconds(1.6))
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.25)) { focusPoint = nil } }
        }
    }

    private func cameraSurface(engine: CameraEngine) -> some View {
        GeometryReader { geo in
            let footer: CGFloat = 164
            let format = engine.activeVideoFormat
            let aspect: CGFloat = engine.mode == .photo ? 4.0 / 3.0 : CGFloat(format.width) / CGFloat(format.height)
            let height: CGFloat = min(geo.size.width * aspect, geo.size.height)
            let y: CGFloat = engine.mode == .photo ? min(54 + height / 2, (geo.size.height - footer) / 2 + 25) : geo.size.height / 2
            ZStack {
                Color.black.ignoresSafeArea()
                viewfinder(engine: engine)
                    .frame(width: geo.size.width, height: height)
                    .clipped()
                    .position(x: geo.size.width / 2, y: y)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: aspect)
                VStack(spacing: 0) {
                    topBar(engine: engine)
                    if showExposure { exposureControl(engine: engine).padding(.horizontal, 28).padding(.top, 8) }
                    Spacer(minLength: 0)
                    if let notice = engine.notice {
                        Text(notice).font(.system(size: 13, weight: .medium))
                            .multilineTextAlignment(.center).padding(10)
                            .background(.black.opacity(0.7), in: Capsule()).padding(.horizontal, 22)
                    }
                    footerView(engine: engine).frame(height: footer)
                }
                zoomControl(engine: engine)
                    .position(x: geo.size.width / 2, y: min(y + height / 2 - (showZoom ? 50 : 30), geo.size.height - footer - 30))
                    .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: aspect)
                if engine.isPreparing {
                    ProgressView().tint(.white).allowsHitTesting(false).transition(.opacity)
                }
                if engine.access == .denied { accessDenied }
            }
        }
    }

    private func activate() async {
        UIApplication.shared.isIdleTimerDisabled = true
        model.orientation.start()
        model.engine.deviceOrientation = model.orientation.current
        await model.engine.start()
        model.syncVolumeShutter(active: active)
    }

    private func viewfinder(engine: CameraEngine) -> some View {
        GeometryReader { geo in
            ZStack {
                ViewfinderLayerView(layer: engine.displayLayer)
                if engine.showsSwitchBlur {
                    Rectangle().fill(.thinMaterial)
                        .overlay(.black.opacity(0.12))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                }
                if model.settings.isGridEnabled { GridOverlay().allowsHitTesting(false) }
                if let focusPoint { FocusMarker().position(focusPoint).allowsHitTesting(false).transition(.opacity) }
                Color.black.opacity(blink ? 0.7 : 0).allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .animation(.easeOut(duration: reduceMotion ? 0.08 : 0.20), value: engine.showsSwitchBlur)
            .gesture(SpatialTapGesture().onEnded { value in
                guard !busy else { return }
                focusPoint = value.location
                engine.setManualFocus(nil)
                engine.focus(atNormalized: CGPoint(x: value.location.x / geo.size.width, y: value.location.y / geo.size.height))
            })
            .simultaneousGesture(zoomAndModeGesture(engine: engine))
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.6).onEnded { _ in engine.toggleLock() })
        }
    }

    private func zoomAndModeGesture(engine: CameraEngine) -> some Gesture {
        MagnifyGesture().exclusively(before: DragGesture(minimumDistance: 55))
                .onChanged { value in
                    if case .first(let magnify) = value {
                        if pinchStart == nil { pinchStart = engine.absoluteZoom }
                        engine.setContinuousZoom((pinchStart ?? engine.absoluteZoom) * Double(magnify.magnification))
                    }
                }.onEnded { value in
                    pinchStart = nil
                    if case .second(let drag) = value {
                        guard abs(drag.translation.width) > abs(drag.translation.height), !engine.isRecording else { return }
                        engine.selectMode(drag.translation.width < 0 ? .video : .photo)
                    }
                }
    }

    private func topBar(engine: CameraEngine) -> some View {
        HStack(spacing: 14) {
            Button { showSettings = true } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
                    .background(.black.opacity(0.60), in: Circle())
            }
                .disabled(engine.isRecording || engine.isCapturing || busy)
                .accessibilityLabel("Настройки")
            if model.housing.isConnected { Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)) }
            if engine.isAELocked { Text("AE/AF LOCK").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.accent) }
            else if engine.manualFocus != nil { Text("MF").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.accent) }
            Spacer(minLength: 0)
            if engine.isRecording {
                Text(Self.time(engine.recordingSeconds)).font(.system(size: 18, weight: .medium, design: .monospaced))
                    .contentTransition(.numericText())
                    .padding(.horizontal, 12).padding(.vertical, 6).background(.red, in: Capsule())
            } else {
                captureFormat(engine: engine)
            }
            Button { withAnimation(.easeInOut(duration: 0.15)) { showExposure.toggle() } } label: {
                Image(systemName: "plusminus.circle").frame(width: 44, height: 44)
                    .foregroundStyle(showExposure || engine.evBias != 0 ? Theme.accent : .white)
                    .background(.black.opacity(0.60), in: Circle())
            }.accessibilityLabel("Экспозиция")
        }
        .font(.system(size: 19, weight: .regular))
        .padding(.horizontal, 12).frame(height: 54)
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.85), .clear], startPoint: .top, endPoint: .bottom)
        }
    }

    private func captureFormat(engine: CameraEngine) -> some View {
        let format = engine.activeVideoFormat
        let label: String
        if engine.mode == .video {
            let resolution = format.openGate ? "OPEN GATE" : (format.width >= 3840 ? "4K" : "1080p")
            label = "\(resolution)  /  \(format.fps)"
        } else if model.settings.capturesRAW {
            label = "RAW  /  12 МП"
        } else {
            label = "HEIF  /  \(engine.activePhotoResolution.label)"
        }
        return Text(label)
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.black.opacity(0.68), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.14)) }
    }

    private func exposureControl(engine: CameraEngine) -> some View {
        HStack(spacing: 12) {
            Text(String(format: "%+.1f", engine.evBias)).font(.system(size: 13, weight: .medium, design: .monospaced)).frame(width: 40)
            Slider(value: Binding(get: { engine.evBias }, set: { engine.setEV($0) }), in: -3 ... 3, step: 1.0 / 3).tint(Theme.accent)
            Button { engine.setEV(0) } label: { Image(systemName: "arrow.counterclockwise").frame(width: 32, height: 36) }
        }.padding(.horizontal, 14).padding(.vertical, 5).background(.black.opacity(0.75), in: Capsule())
    }

    private func zoomControl(engine: CameraEngine) -> some View {
        VStack(spacing: 8) {
            if showZoom {
                HStack {
                    Text(String(format: "%.1f×", engine.absoluteZoom)).font(.system(size: 12, weight: .semibold, design: .monospaced)).frame(width: 46)
                    Slider(value: Binding(get: { log2(engine.absoluteZoom) }, set: { engine.setContinuousZoom(pow(2, $0)) }),
                           in: log2(engine.zoomRange.lowerBound) ... log2(max(engine.zoomRange.upperBound, engine.zoomRange.lowerBound + 0.01)))
                    .tint(Theme.accent)
                    .accessibilityLabel("Зум")
                }
                .padding(.horizontal, 14).frame(width: 290, height: 44).background(.black.opacity(0.75), in: Capsule())
                .transition(.opacity.combined(with: .offset(y: 6)))
            }
            HStack(spacing: 0) {
                ForEach(engine.zoomStops) { stop in
                    let selected = engine.zoomReading.stop == stop
                    Button { Haptics.selection(); engine.selectZoom(stop) } label: {
                        Text(selected ? String(format: "%.1f×", engine.absoluteZoom) : stop.label)
                            .font(.system(size: selected ? 15 : 13, weight: .semibold))
                            .foregroundStyle(selected ? Theme.accent : .white)
                            .frame(width: 44, height: 44)
                            .background { if selected { Circle().fill(Theme.accent.opacity(0.16)).padding(2) } }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { showZoom.toggle() }
                } label: {
                    Image(systemName: "dial.medium")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(showZoom ? Theme.accent : .white)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showZoom ? "Скрыть шкалу зума" : "Показать шкалу зума")
            }
            .padding(.horizontal, 4)
            .background(.black.opacity(0.68), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.16)).allowsHitTesting(false) }
        }
        .disabled(engine.isPreparing)
    }

    private func footerView(engine: CameraEngine) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 30) {
                mode(.video, title: "ВИДЕО", engine: engine)
                mode(.photo, title: "ФОТО", engine: engine)
            }
            .padding(.horizontal, 18)
            .background(.black.opacity(0.64), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.12)).allowsHitTesting(false) }
            HStack {
                Button { showGallery = true } label: {
                    Group {
                        if let record = model.captures.first { CaptureThumbnail(record: record) }
                        else { Image(systemName: "photo").font(.system(size: 23)).frame(maxWidth: .infinity, maxHeight: .infinity).background(.white.opacity(0.12)) }
                    }.frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .disabled(engine.isRecording || engine.isCapturing || busy)
                .accessibilityLabel("Галерея и редактор")
                Spacer()
                Button { engine.shutterTapped() } label: {
                    ZStack {
                        Circle().strokeBorder(engine.mode == .video ? .red.opacity(0.70) : .white.opacity(0.9), lineWidth: 2)
                            .frame(width: 78, height: 78)
                        RoundedRectangle(cornerRadius: engine.isRecording ? 6 : 32)
                            .fill(engine.mode == .video ? .red : .white)
                            .frame(width: engine.isRecording ? 30 : 64, height: engine.isRecording ? 30 : 64)
                    }
                    .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: engine.isRecording)
                    .animation(.easeInOut(duration: 0.18), value: engine.mode)
                }
                .buttonStyle(PressableStyle())
                .disabled(engine.isCapturing || engine.phase == .startingRecording || engine.phase == .finishingRecording)
                .accessibilityLabel(engine.isRecording ? "Остановить запись" : "Снять")
                Spacer()
                Button { engine.flipCamera() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath.camera").font(.system(size: 24)).frame(width: 48, height: 48)
                        .background(.white.opacity(0.12), in: Circle())
                }.disabled(engine.isRecording || engine.isCapturing || busy).accessibilityLabel("Переключить камеру")
            }.padding(.horizontal, 30)

        }
        .frame(maxWidth: .infinity).padding(.bottom, 14)
        .background { LinearGradient(colors: [.black.opacity(engine.mode == .photo ? 1 : 0), .black.opacity(0.8)], startPoint: .top, endPoint: .bottom).ignoresSafeArea(edges: .bottom) }
    }

    private func mode(_ value: CaptureMode, title: String, engine: CameraEngine) -> some View {
        Button { Haptics.selection(); engine.selectMode(value) } label: {
            Text(title).font(.system(size: 13, weight: .semibold)).tracking(1)
                .foregroundStyle(engine.mode == value ? Theme.accent : .white.opacity(0.8)).frame(height: 36)
                .overlay(alignment: .bottom) {
                    if engine.mode == value {
                        Capsule().fill(Theme.accent).frame(width: 18, height: 2)
                            .matchedGeometryEffect(id: "mode", in: modeSelection)
                    }
                }
        }.buttonStyle(.plain)
            .accessibilityAddTraits(engine.mode == value ? .isSelected : [])
            .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: engine.mode)
    }

    private var alertBinding: Binding<Bool> {
        Binding(get: { model.alert != nil || model.engine.message != nil }, set: { shown in if !shown { model.alert = nil; model.engine.message = nil } })
    }
    private var accessDenied: some View {
        VStack(spacing: 18) {
            Text("Нет доступа к камере").font(.title2.bold())
            Button("Открыть настройки") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
        }.padding(24).background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 20))
    }
    private static func time(_ seconds: Double) -> String { String(format: "%02d:%02d", max(Int(seconds), 0) / 60, max(Int(seconds), 0) % 60) }
}
