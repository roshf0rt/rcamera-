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
    @State private var focusPoint: CGPoint?
    @State private var zoomStart: Double?
    @State private var pinching = false
    @GestureState private var zoomGestureActive = false
    @State private var blink = false
    private let panel = Color(red: 0.045, green: 0.07, blue: 0.08)

    private var active: Bool { scenePhase == .active && !showSettings && !showGallery }
    private var busy: Bool { model.engine.isPreparing || model.engine.isConfiguring }

    var body: some View {
        let engine = model.engine
        cameraLifecycle(engine: engine)
            .onChange(of: engine.isCapturing) { _, capturing in
                if capturing {
                    blink = true
                    withAnimation(.easeOut(duration: 0.18)) { blink = false }
                }
            }
            .onChange(of: engine.mode) { _, _ in
                withAnimation(.easeOut(duration: 0.16)) {
                    showExposure = false
                    resetGestures()
                }
            }
            .onChange(of: engine.lens == .front) { _, _ in resetGestures() }
            .onChange(of: zoomGestureActive) { _, active in
                if !active { zoomStart = nil; pinching = false }
            }
            .task(id: focusPoint) { await hideFocusMarker() }
    }

    private func cameraPresentation(engine: CameraEngine) -> some View {
        cameraSurface(engine: engine)
            .background(.black)
            .foregroundStyle(.white)
            .statusBarHidden()
            .background {
                HousingKeyHost(active: active) { action, factor in engine.housingAction(action, factor: factor) }
            }
            .sheet(isPresented: $showSettings) { UnderwaterSettingsView() }
            .fullScreenCover(isPresented: $showGallery) { GalleryView() }
            .alert("RWater", isPresented: alertBinding) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.alert ?? engine.message ?? "")
            }
    }

    private func cameraLifecycle(engine: CameraEngine) -> some View {
        cameraPresentation(engine: engine)
            .environment(\.iconRotation, model.orientation.current.iconRotation)
            .task { await activate() }
            .onChange(of: model.orientation.current) { _, held in
                engine.deviceOrientation = held
                resetGestures()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active, !showGallery {
                    Task { await activate() }
                } else if phase == .background {
                    engine.stop()
                    model.syncVolumeShutter(active: false)
                    model.orientation.stop()
                    UIApplication.shared.isIdleTimerDisabled = false
                }
            }
            .onChange(of: active) { _, value in model.syncVolumeShutter(active: value) }
            .onChange(of: engine.isPreparing) { _, _ in model.syncVolumeShutter(active: active) }
            .onChange(of: showGallery) { _, shown in
                if shown { engine.stop() } else { Task { await activate() } }
            }
    }

    private func resetGestures() {
        zoomStart = nil
        pinching = false
        focusPoint = nil
    }

    private func hideFocusMarker() async {
        guard focusPoint != nil else { return }
        try? await Task.sleep(for: .seconds(1.6))
        if !Task.isCancelled {
            withAnimation(.easeOut(duration: 0.25)) { focusPoint = nil }
        }
    }

    private func cameraSurface(engine: CameraEngine) -> some View {
        GeometryReader { geo in
            let held = model.orientation.current
            let landscape = held != .portrait
            let top: CGFloat = landscape ? (held == .landscapeLeft ? 56 : 124) : 50
            let bottom: CGFloat = landscape ? (held == .landscapeLeft ? 124 : 56) : 151
            let availableHeight = max(1, geo.size.height - top - bottom)
            let format = engine.activeVideoFormat
            let aspect = engine.mode == .photo ? 4.0 / 3.0 : CGFloat(format.width) / CGFloat(format.height)
            let width = min(geo.size.width, availableHeight / aspect)
            let height = width * aspect

            ZStack {
                panel.ignoresSafeArea()
                Color.black
                    .frame(height: availableHeight)
                    .position(x: geo.size.width / 2, y: top + availableHeight / 2)
                viewfinder(engine: engine)
                    .frame(width: width, height: height)
                    .clipped()
                    .position(x: geo.size.width / 2, y: top + availableHeight / 2)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.19), value: aspect)
                if landscape {
                    landscapeControls(engine: engine)
                        .frame(width: geo.size.height, height: geo.size.width)
                        .rotationEffect(.degrees(held.iconRotation))
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    VStack(spacing: 0) {
                        topBar(engine: engine).frame(height: top)
                        Spacer(minLength: 0)
                        portraitControls(engine: engine).frame(height: bottom)
                    }
                }
                if showExposure {
                    exposureControl(engine: engine)
                        .frame(width: min(280, landscape ? geo.size.height - 180 : geo.size.width - 24))
                        .rotationEffect(.degrees(held.iconRotation))
                        .position(x: geo.size.width / 2, y: landscape ? geo.size.height / 2 : top + 26)
                        .transition(.opacity)
                }
                if let notice = engine.notice ?? engine.recordingBlockReason {
                    Text(notice)
                        .font(.footnote.weight(.medium))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(panel.opacity(0.94), in: RoundedRectangle(cornerRadius: 9))
                        .frame(maxWidth: 250)
                        .rotationEffect(.degrees(held.iconRotation))
                        .position(x: geo.size.width / 2, y: landscape ? geo.size.height / 2 : top + availableHeight - 38)
                        .allowsHitTesting(false)
                }
                if engine.isPreparing {
                    ProgressView().tint(Theme.accent).allowsHitTesting(false)
                }
                if engine.access == .denied { accessDenied }
            }
        }
    }

    private func landscapeControls(engine: CameraEngine) -> some View {
        HStack(spacing: 4) {
            VStack(spacing: 10) {
                settingsButton(engine: engine)
                captureFormat(engine: engine)
                exposureButton(engine: engine)
                if engine.mode == .video { whiteBalanceButton(engine: engine) }
            }
            .frame(width: 56)
            Spacer(minLength: 0)
            zoomStops(engine: engine, vertical: true).frame(width: 40)
            VStack(spacing: 7) {
                modeSelector(engine: engine, compact: true)
                shutter(engine: engine)
                HStack(spacing: 4) {
                    galleryButton(engine: engine)
                    flipButton(engine: engine)
                }
            }
            .frame(width: 80)
        }
    }

    private func portraitControls(engine: CameraEngine) -> some View {
        VStack(spacing: 2) {
            zoomStops(engine: engine, vertical: false)
            modeSelector(engine: engine)
            HStack {
                galleryButton(engine: engine)
                Spacer()
                shutter(engine: engine)
                Spacer()
                flipButton(engine: engine)
            }
            .padding(.horizontal, 24)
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
                ViewfinderLayerView(layer: engine.viewfinderLayer)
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
            .overlay(alignment: .topLeading) {
                if !engine.rgbClipping.isEmpty, !busy {
                    rgbWarning(engine.rgbClipping).padding(10)
                }
            }
            .contentShape(Rectangle())
            .animation(.easeOut(duration: reduceMotion ? 0.08 : 0.20), value: engine.showsSwitchBlur)
            .gesture(SpatialTapGesture().onEnded { value in
                guard !busy else { return }
                focusPoint = value.location
                engine.setManualFocus(nil)
                engine.focus(atNormalized: CGPoint(x: value.location.x / geo.size.width, y: value.location.y / geo.size.height))
            })
            .simultaneousGesture(viewfinderZoom(engine: engine))
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.6).onEnded { _ in engine.toggleLock() })
        }
    }

    private func viewfinderZoom(engine: CameraEngine) -> some Gesture {
        MagnifyGesture().simultaneously(with: DragGesture(minimumDistance: 8, coordinateSpace: .global))
            .updating($zoomGestureActive) { _, active, _ in active = true }
            .onChanged { value in
                if let magnify = value.first {
                    if !pinching {
                        zoomStart = engine.absoluteZoom
                        pinching = true
                    }
                    engine.setContinuousZoom((zoomStart ?? engine.absoluteZoom) * Double(magnify.magnification))
                } else if let drag = value.second, !pinching {
                    dragZoom(drag.translation, engine: engine)
                }
            }
            .onEnded { _ in
                zoomStart = nil
                pinching = false
            }
    }

    private func dragZoom(_ translation: CGSize, engine: CameraEngine) {
        let held = model.orientation.current
        let travel = held.rightwardTravel(dx: translation.width, dy: translation.height)
        let cross = held.upwardTravel(dx: translation.width, dy: translation.height)
        if zoomStart == nil {
            guard abs(travel) > abs(cross) else { return }
            zoomStart = engine.absoluteZoom
        }
        guard let zoomStart else { return }
        engine.setContinuousZoom(UnderwaterProfile.draggedZoom(from: zoomStart, travel: travel))
    }

    private func topBar(engine: CameraEngine) -> some View {
        HStack {
            settingsButton(engine: engine)
            Spacer()
            captureFormat(engine: engine)
            Spacer()
            if engine.mode == .video { whiteBalanceButton(engine: engine) }
            exposureButton(engine: engine)
        }
        .padding(.horizontal, 12)
    }

    private func whiteBalanceButton(engine: CameraEngine) -> some View {
        Button { engine.toggleWhiteBalanceHold() } label: {
            VStack(spacing: 2) {
                Text("WB").font(.system(size: 12, weight: .semibold, design: .monospaced))
                Text(engine.whiteBalanceHeld ? "LOCK" : "AUTO")
                    .font(.system(size: 8, weight: .medium, design: .monospaced))
            }
            .foregroundStyle(engine.whiteBalanceHeld ? Theme.accent : .white.opacity(0.82))
            .frame(width: 44, height: 44)
        }
        .buttonStyle(PressableStyle())
        .disabled(busy)
        .accessibilityLabel("Баланс белого")
        .accessibilityValue(engine.whiteBalanceHeld ? "Зафиксирован" : "Авто")
    }

    private func rgbWarning(_ channels: RGBClipping) -> some View {
        let names = [(RGBClipping.red, "R"), (.green, "G"), (.blue, "B")]
            .compactMap { channels.contains($0.0) ? $0.1 : nil }.joined(separator: " ")
        return Text("Пересвет \(names)")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(.black.opacity(0.72), in: Capsule())
            .followsDevice()
            .allowsHitTesting(false)
    }

    private func settingsButton(engine: CameraEngine) -> some View {
        Button { showSettings = true } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 19, weight: .medium))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(PressableStyle())
        .disabled(engine.isRecording || engine.isCapturing || busy)
        .accessibilityLabel("Настройки")
    }

    private func exposureButton(engine: CameraEngine) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.13)) { showExposure.toggle() }
        } label: {
            Image(systemName: "plusminus.circle")
                .font(.system(size: 21))
                .foregroundStyle(showExposure || engine.evBias != 0 ? Theme.accent : .white)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel("Экспозиция")
    }

    @ViewBuilder
    private func captureFormat(engine: CameraEngine) -> some View {
        if engine.mode == .photo {
            Menu {
                UnderwaterPhotoFormatPicker()
                if UnderwaterPhotoFormat(settings: model.settings) != .bayer {
                    UnderwaterPhotoResolutionPicker()
                }
                if !model.settings.capturesRAW, model.settings.photoResolution == .mp12 {
                    UnderwaterPhotoQualityPicker(selection: model.binding(\.photoCaptureQuality))
                }
            } label: {
                formatLabel(engine: engine)
                    .frame(minHeight: 44)
            }
            .disabled(busy || engine.isCapturing)
            .accessibilityHint("Открывает форматы фото")
        } else {
            formatLabel(engine: engine)
        }
    }

    private func formatLabel(engine: CameraEngine) -> some View {
        let format = engine.activeVideoFormat
        let title: String
        let detail: String
        if engine.isRecording {
            title = Self.time(engine.recordingSeconds)
            detail = ""
        } else if engine.mode == .video {
            title = format.openGate ? "OPEN GATE" : (format.width >= 3840 ? "4K" : "1080p")
            let color = engine.appleLog2Active ? "LOG 2" : (engine.appleLogActive ? "LOG" : "SDR")
            detail = "\(format.fps) FPS  ·  \(color)"
        } else {
            let photoFormat = UnderwaterPhotoFormat(settings: model.settings)
            title = photoFormat == .proRAW ? "PRO RAW" : photoFormat.label.uppercased()
            let resolution = model.settings.capturesRAW && !engine.rawAvailable && !busy ? "НЕДОСТУПНО" : engine.activePhotoResolution.label
            detail = engine.isCapturing ? "СЪЁМКА" : (!engine.photoReady && !busy ? "ОЖИДАНИЕ" :
                resolution)
        }
        return VStack(spacing: 2) {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(engine.isRecording ? .red : .white)
                .contentTransition(.numericText())
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(engine.appleLogActive ? Theme.accent : .white.opacity(0.58))
            }
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }

    private func exposureControl(engine: CameraEngine) -> some View {
        HStack(spacing: 12) {
            Text(String(format: "%+.1f", engine.evBias))
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .frame(width: 38)
            Slider(value: Binding(get: { engine.evBias }, set: { engine.setEV($0) }), in: -3 ... 3, step: 1.0 / 3)
                .tint(Theme.accent)
                .accessibilityLabel("Экспозиция")
            Button { engine.setEV(0) } label: { Image(systemName: "arrow.counterclockwise").frame(width: 32, height: 36) }
        }
        .padding(.horizontal, 14).padding(.vertical, 5)
        .background(panel.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
    }

    private func zoomStops(engine: CameraEngine, vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            ForEach(engine.zoomStops) { stop in
                let selected = engine.zoomReading.stop == stop
                Button {
                    Haptics.selection()
                    engine.selectZoom(stop)
                } label: {
                    Text(selected ? String(format: "%.1f×", engine.absoluteZoom) : "\(stop.label)×")
                        .font(.system(size: 13, weight: selected ? .bold : .medium, design: .monospaced))
                        .foregroundStyle(selected ? Theme.accent : .white.opacity(0.7))
                        .padding(.horizontal, 4)
                        .frame(minWidth: 39, minHeight: 34)
                        .background { if selected { RoundedRectangle(cornerRadius: 8).fill(Theme.accent.opacity(0.12)) } }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .frame(minHeight: 37)
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { dragZoom($0.translation, engine: engine) }
                .onEnded { _ in zoomStart = nil }
        )
        .disabled(engine.isPreparing)
    }

    private func modeSelector(engine: CameraEngine, compact: Bool = false) -> some View {
        let layout = compact ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 18))
        return layout {
            mode(.video, title: "Видео", engine: engine, compact: compact)
            mode(.photo, title: "Фото", engine: engine, compact: compact)
        }
    }

    private func mode(_ value: CaptureMode, title: String, engine: CameraEngine, compact: Bool) -> some View {
        let selected = engine.mode == value
        return Button {
            Haptics.selection()
            engine.selectMode(value)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? Theme.accent : .white.opacity(0.62))
                .frame(minWidth: 47, minHeight: compact ? 26 : 34)
                .overlay(alignment: .bottom) {
                    if selected { Capsule().fill(Theme.accent).frame(width: 12, height: 2) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func shutter(engine: CameraEngine) -> some View {
        Button { engine.shutterTapped() } label: {
            let video = engine.mode == .video
            ZStack {
                Circle().strokeBorder(.white.opacity(0.82), lineWidth: 1.5).frame(width: 68, height: 68)
                RoundedRectangle(cornerRadius: engine.isRecording ? 7 : 30)
                    .fill(video ? Color(red: 1, green: 0.29, blue: 0.34) : .white)
                    .frame(width: engine.isRecording ? 27 : 56, height: engine.isRecording ? 27 : 56)
            }
            .opacity(engine.recordingBlockReason != nil || (!video && (!engine.photoReady || engine.isCapturing)) ? 0.45 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: engine.isRecording)
        }
        .buttonStyle(PressableStyle())
        .disabled(engine.phase == .startingRecording || engine.phase == .finishingRecording)
        .accessibilityLabel(engine.isRecording ? "Остановить запись" : "Снять")
    }

    private func galleryButton(engine: CameraEngine) -> some View {
        Button { showGallery = true } label: {
            Group {
                if let record = model.captures.first {
                    CaptureThumbnail(record: record)
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 17))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.white.opacity(0.09))
                }
            }
            .frame(width: 35, height: 35)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .frame(width: 44, height: 44)
        }
        .buttonStyle(PressableStyle())
        .disabled(engine.isRecording || engine.isCapturing || busy)
        .accessibilityLabel("Галерея")
    }

    private func flipButton(engine: CameraEngine) -> some View {
        Button { engine.flipCamera() } label: {
            Image(systemName: "camera.rotate")
                .font(.system(size: 21, weight: .medium))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(PressableStyle())
        .disabled(engine.isRecording || engine.isCapturing || busy)
        .accessibilityLabel("Переключить камеру")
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
