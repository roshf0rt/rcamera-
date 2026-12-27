import CameraCore
import CoreVideo
import SwiftUI

/// The saved file is only replaced on Done. Each drag records one undo step.
struct RedevelopView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let recordID: UUID

    @State private var duration = 0.0
    @State private var previews = PreviewQueue()
    @State private var fps = 30.0
    @GestureState private var heldTab: Tab?
    private var rendered: PhotoEdit {
        guard let heldTab else { return edit.effective() }
        var previewEdit = edit
        previewEdit.toggleGroup(effects(for: heldTab))
        return previewEdit.effective()
    }
    @State private var edit = PhotoEdit()
    @State private var initial = PhotoEdit()
    @State private var history = EditHistory<PhotoEdit>()
    @State private var gestureStart: PhotoEdit?
    @State private var tab = Tab.light
    @State private var light = Light.contrast
    @State private var color = ColorTool.variance
    @State private var texture = Texture.grain
    @State private var cropTool = CropTool.format
    @State private var histogram: Histogram?
    @State private var source: PhotoPipeline.Source?
    @State private var base: PreviewFrame?
    @State private var referenceBase: PreviewFrame?
    @State private var thumbnailBase: PreviewFrame?
    @State private var worker = PreviewWorker()
    @State private var baseEV: Double?
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var preview: UIImage?
    @State private var original: UIImage?
    @State private var reference: UIImage?
    @State private var isSaving = false
    @State private var loaded = false
    @State private var originalLongSide: Int?
    @State private var zoomed = false
    @State private var baseScale: Float = 0.35
    @State private var naming = false
    @State private var newName = ""
    @State private var failure: String?
    @State private var savedName: String?
    @GestureState private var comparing = false

    private var record: CaptureRecord? { model.captures.first { $0.id == recordID } }
    private var isVideo: Bool { record?.kind == .video }
    private var preset: Preset? { model.preset(id: edit.presetID) }
    private var hasPair: Bool { preset?.hasCrossover == true && !model.hasAnyLUT(edit.presetID) }
    private var editingPresets: [Preset] {
        record?.importedRAWExtension == nil ? model.visiblePresets : [AppModel.importedOriginalPreset] + model.visiblePresets
    }

    private var arri: Bool { hasPair && edit.presetID == ArriLook.presetID }

    private struct ReferenceKey: Equatable {
        var crop: PhotoCrop
        var ready: Bool
    }

    private struct RenderKey: Equatable {
        var edit: PhotoEdit
        var ready: Bool
        var zoom: Bool
        var dragging: Bool
    }

    var body: some View {
        GeometryReader { geo in
            let angle = model.orientation.current.iconRotation
            let wide = angle != 0
            let w = wide ? geo.size.height : geo.size.width
            let h = wide ? geo.size.width : geo.size.height
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            VStack(spacing: 0) {
                topBar
                layout {
                    media
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .top) {
                            if let heldTab {
                                Text((effects(for: heldTab).isSubset(of: edit.disabled) ? "With " : "Without ") + heldTab.rawValue).font(.caption.bold())
                                    .padding(8).background(.black.opacity(0.75), in: Capsule())
                                    .padding(6).allowsHitTesting(false)
                            }
                        }
                    VStack(spacing: 0) {
                        panel
                            .frame(height: 164, alignment: .top)
                            .padding(.horizontal, 12)
                            .padding(.top, 6)
                        tabBar
                    }
                    .frame(width: wide ? min(w * 0.48, 362) : w)
                }
            }
            .frame(width: w, height: h)
            .rotationEffect(.degrees(angle))
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .background(Color(white: 0.065).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .disabled(isSaving)
        .interactiveDismissDisabled(edit != initial || isSaving)
        .task { await load() }
        .onChange(of: RenderKey(edit: rendered, ready: source != nil, zoom: zoomed, dragging: gestureStart != nil), initial: true) { _, key in
            if key.ready { previews.submit { await renderPreview(key) } }
        }
        .onDisappear { previews.cancel() }
        .task(id: tab == .looks && source != nil) { await prepareThumbnails() }
        .task(id: ReferenceKey(crop: rendered.crop, ready: source != nil && (referenceBase != nil || comparing))) {
            reference = nil
            if referenceBase != nil || comparing { await loadReference() }
        }
        .task(id: savedName) {
            guard savedName != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { savedName = nil }
        }
        .alert("Save as preset", isPresented: $naming) {
            TextField("Preset name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Save") { saveLook() }
        } message: {
            Text("Includes the look, light, colour and texture. Exposure, trim and framing stay with the original.")
        }
        .alert(isVideo ? "Video editor" : "Photo editor", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    @ViewBuilder private var media: some View {
        if isVideo, let record {
            if loaded {
                VideoEditPreview(record: record, edit: rendered, duration: $duration, fps: $fps)
            } else { ProgressView() }
        } else {
            previewArea
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button { dismiss() } label: { icon("xmark") }.accessibilityLabel("Cancel")
            Button { edit = history.undo(edit) } label: { icon("arrow.uturn.backward") }
                .disabled(!history.canUndo).accessibilityLabel("Undo")
            Button { edit = history.redo(edit) } label: { icon("arrow.uturn.forward") }
                .disabled(!history.canRedo).accessibilityLabel("Redo")
            Spacer(minLength: 0)
            if isVideo && loaded {
                Menu {
                    Picker("Input profile", selection: Binding(get: { edit.videoInput }, set: { profile in
                        change { $0.videoInput = profile }
                    })) {
                        ForEach(AppSettings.VideoProfile.allCases, id: \.self) { profile in
                            Text(profile.rawValue).tag(profile)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(edit.videoInput.rawValue).lineLimit(1).minimumScaleFactor(0.7)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.caption.bold()).padding(.horizontal, 8).frame(height: 34)
                    .background(Color.white.opacity(0.09), in: Capsule())
                }
                .accessibilityLabel("Input profile").accessibilityValue(edit.videoInput.rawValue)
                Spacer(minLength: 0)
            }
            Menu {
                Button {
                    newName = (preset?.name ?? "Photo") + " Edit"
                    naming = true
                } label: { Label("Save as preset", systemImage: "plus.square") }
                Button { change { $0 = initial } } label: {
                    Label("Reset edits", systemImage: "arrow.counterclockwise")
                }.disabled(edit == initial)
                if let record, model.fileExists(.rawDNG, for: record) {
                    ShareLink(item: model.url(.rawDNG, for: record)) {
                        Label("Share RAW", systemImage: "square.and.arrow.up")
                    }
                }
            } label: { icon("ellipsis") }.accessibilityLabel("Edit options")
            Button { Task { await save() } } label: {
                Image(systemName: "checkmark").font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.black).frame(width: 42, height: 42).background(Circle().fill(Theme.accent))
            }
            .disabled(isVideo ? duration <= 0 : source == nil)
            .accessibilityLabel("Done")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .frame(height: 54)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 16, weight: .medium))
            .frame(width: 42, height: 42).background(Circle().fill(Color.white.opacity(0.06)))
    }

    private var previewArea: some View {
        ZStack {
            Color.black
            if let shown = comparing ? (reference ?? original) : (preview ?? original) {
                ZoomableImage(image: shown, isZoomed: $zoomed)
                    .simultaneousGesture(
                        LongPressGesture(minimumDuration: 0.25).sequenced(before: DragGesture(minimumDistance: 0))
                            .updating($comparing) { state, held, _ in
                                if case .second(true, _) = state { held = true }
                            }
                    )
            } else { ProgressView() }
            if isSaving { ProgressView().controlSize(.large) }
        }
        .clipped()
        .overlay(alignment: .topLeading) {
            if tab == .light, !comparing, let histogram {
                ZStack {
                    HistogramView(histogram: histogram).opacity(0.65)
                    if light == .contrast { curveGraph }
                }
                .padding(7).frame(width: 112, height: 68)
                .background(.black.opacity(0.60), in: RoundedRectangle(cornerRadius: 9))
                .padding(10).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            Text(comparing ? "Original" : savedName ?? preset?.name ?? "")
                .font(.caption.weight(.medium)).padding(.horizontal, 11).padding(.vertical, 6)
                .background(.black.opacity(0.6), in: Capsule()).padding(10).allowsHitTesting(false)
        }
    }

    private var curveGraph: some View {
        Canvas { context, size in
            var curve = Path()
            for step in 0...64 {
                let x = Double(step) / 64
                let y = rendered.grade.lightness(x)
                let point = CGPoint(x: CGFloat(x) * size.width, y: CGFloat(1 - y) * size.height)
                if step == 0 { curve.move(to: point) } else { curve.addLine(to: point) }
            }
            context.stroke(curve, with: .color(Theme.accent), lineWidth: 1.5)
            let pivot = rendered.grade.pivot
            let px = CGFloat(pivot) * size.width
            let py = CGFloat(1 - rendered.grade.lightness(pivot)) * size.height
            let dot = CGRect(x: px - 3, y: py - 3, width: 6, height: 6)
            context.fill(Path(ellipseIn: dot), with: .color(.white))
        }
    }

    enum Tab: String, CaseIterable {
        case light = "Light", color = "Color", texture = "Texture", crop = "Crop", looks = "Looks", trim = "Trim"
        var effects: Set<EditEffect> {
            switch self {
            case .light: EditEffect.light
            case .color: EditEffect.color
            case .texture: EditEffect.texture
            case .crop: [.crop]
            case .looks: [.look]
            case .trim: [.trim]
            }
        }
        var symbol: String {
            switch self {
            case .light: "chart.xyaxis.line"
            case .color: "paintpalette"
            case .texture: "circle.hexagongrid"
            case .crop: "crop"
            case .looks: "camera.filters"
            case .trim: "scissors"
            }
        }
    }
    enum Light: String, CaseIterable { case exposure = "Exposure", contrast = "Contrast", zones = "Shadows / Highlights" }
    enum ColorTool: String, CaseIterable { case saturation = "Saturation", variance = "Variance", crossover = "Crossover", strength = "LUT Strength" }
    enum Texture: String, CaseIterable { case grain = "Grain", halation = "Halation", bloom = "Bloom" }
    enum CropTool: String, CaseIterable { case format = "Format", position = "Position" }

    private func effects(for item: Tab) -> Set<EditEffect> {
        if arri && item == .color { return EditEffect.color.subtracting([.crossover]) }
        return item.effects
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases.filter { $0 != .trim || isVideo }, id: \.self) { item in
                let off = effects(for: item).isSubset(of: edit.disabled)
                VStack(spacing: 5) {
                    Image(systemName: heldTab == item ? (off ? "eye" : "eye.slash") : item.symbol)
                        .font(.system(size: 19)).frame(height: 23)
                    Text(item.rawValue).font(.system(size: 12, weight: .medium)).strikethrough(off)
                        .lineLimit(1).minimumScaleFactor(0.72)
                }
                .foregroundStyle(heldTab == item ? .white : (tab == item ? Theme.accent : Color.white.opacity(0.72)))
                .frame(maxWidth: .infinity).frame(height: 54).contentShape(Rectangle())
                .onTapGesture { selectTab(item) }
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5, maximumDistance: 24)
                        .sequenced(before: DragGesture(minimumDistance: 0))
                        .updating($heldTab) { value, state, _ in
                            if case .second(true, _) = value { state = item }
                        }
                )
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(off ? "Off" : "On")
                .accessibilityHint("Tap the selected tab to toggle. Hold to compare.")
                .accessibilityAction { selectTab(item) }
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
        }
        .padding(.horizontal, 8).haptic(.selection, trigger: tab)
    }

    private func selectTab(_ item: Tab) {
        if item == .color { color = activeColorTool }
        Diagnostics.log("editor.tab \(item.rawValue) toggle=\(tab == item)")
        if tab == item {
            change { $0.toggleGroup(effects(for: item)) }
        } else {
            tab = item
        }
    }

    private func chips<T: Hashable & RawRepresentable>(_ items: [T], _ selection: Binding<T>) -> some View where T.RawValue == String {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(items, id: \.self) { item in
                    let active = item == selection.wrappedValue
                    Button { selection.wrappedValue = item } label: {
                        Text(item.rawValue).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(active ? Color.black : Color.white)
                            .padding(.horizontal, 12).frame(height: 31)
                            .background(active ? Color.white : Theme.chrome, in: Capsule())
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }.frame(height: 32)
    }

    @ViewBuilder private var panel: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch tab {
            case .light: lightControls
            case .color: colorControls
            case .texture: textureControls
            case .crop: cropControls
            case .looks: lookControls
            case .trim: trimControls
            }
        }.tint(Theme.accent)
    }

    @ViewBuilder private var trimControls: some View {
        if let record {
            HStack(spacing: 8) {
                effectSwitch(.trim, "Trim")
                Text(String(format: "%.2f s", duration * (edit.trim.end - edit.trim.start)))
                    .font(.subheadline.monospacedDigit())
                Spacer()
                Text("Sound").font(.caption)
                effectSwitch(.audio, "Sound")
                Button("Reset") { change { $0.trim = VideoTrim(); $0.disabled.remove(.trim) } }
            }.frame(height: 32)
            ClipTimeline(url: model.url(.video, for: record), duration: duration, fps: fps,
                         trim: $edit.trim, onGesture: trackGesture)
                .disabled(edit.disabled.contains(.trim) || duration <= 0)
                .opacity(edit.disabled.contains(.trim) ? 0.4 : 1)
        }
    }

    private func trackGesture(_ active: Bool) {
        if active {
            if gestureStart == nil { gestureStart = edit }
        } else if let start = gestureStart {
            history.record(from: start, to: edit)
            gestureStart = nil
        }
    }

    private func effectSwitch(_ effect: EditEffect, _ label: String) -> some View {
        let enabled = !edit.disabled.contains(effect)
        return EffectSwitch(label: label, enabled: enabled) {
            change { next in
                if enabled { next.disabled.insert(effect) }
                else { next.disabled.remove(effect) }
            }
        }
    }

    private func change(_ update: (inout PhotoEdit) -> Void) {
        var next = edit
        update(&next)
        history.record(from: edit, to: next)
        edit = next
    }

    private func slider(_ label: String, _ value: Binding<Double>, effect: EditEffect? = nil, range: ClosedRange<Double> = -1...1,
                        reset: Double = 0, percent: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack {
                if let effect {
                    let off = edit.disabled.contains(effect)
                    Button {
                        change { $0.toggleGroup([effect]) }
                    } label: {
                        Text(label).strikethrough(off).opacity(off ? 0.55 : 1)
                            .padding(.trailing, 16).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(off ? "Off" : "On")
                } else {
                    Text(label)
                }
                Spacer()
                Text(percent ? String(format: "%.0f%%", value.wrappedValue * 100) : String(format: "%.2f", value.wrappedValue))
                    .monospacedDigit().foregroundStyle(Theme.accent)
            }.font(.system(size: 14, weight: .medium))
            HStack(spacing: 8) {
                ResettableSlider(value: value, range: range, reset: reset, onEditingChanged: trackGesture)
                    .disabled(effect.map { edit.disabled.contains($0) } ?? false)
                    .opacity(effect.map { edit.disabled.contains($0) ? 0.35 : 1.0 } ?? 1)
            }

        }
    }

    @ViewBuilder private var lightControls: some View {
        chips(Light.allCases, $light)
        switch light {
        case .exposure:
            slider("Exposure · EV", $edit.exposure, effect: .exposure, range: EVScale.range)
            slider("Black Point", $edit.grade.blackPoint, effect: .blackPoint)
        case .contrast:
            slider("S-Curve Contrast", $edit.grade.contrast, effect: .contrast)
            slider("Pivot", $edit.grade.pivot, effect: .pivot, range: 0.05...0.95, reset: 0.5)
        case .zones:
            slider("Highlights", $edit.grade.highlights, effect: .highlights)
            slider("Shadows", $edit.grade.shadows, effect: .shadows)
        }
    }

    private var activeColorTool: ColorTool {
        switch color {
        case .strength, .crossover: return arri ? .strength : (hasPair ? .crossover : .variance)
        default: return color
        }
    }

    private var strengthSlider: some View {
        slider("LUT Strength", $edit.strength, range: 0...1, reset: 1, percent: true)
            .disabled(edit.disabled.contains(.look) || (!hasPair && !model.hasAnyLUT(edit.presetID)))
    }

    @ViewBuilder private var colorControls: some View {
        let tools: [ColorTool] = hasPair ? [.saturation, .variance, arri ? .strength : .crossover] : [.saturation, .variance]
        chips(tools, Binding(get: { activeColorTool }, set: { color = $0 }))
        switch activeColorTool {
        case .strength: strengthSlider
        case .variance:
            slider("Color Variance", $edit.grade.variance, effect: .variance, percent: true)
                .disabled(rendered.grade.monochrome || rendered.grade.saturation == 0)
            if rendered.grade.monochrome || rendered.grade.saturation == 0 {
                Text("Restore colour to adjust hues.").font(.caption)
            } else if ["preset-2", "video-chromadark", "video-monobw"].contains(edit.presetID) && rendered.strength >= 1 {
                Text("Lower LUT Strength to restore colour.").font(.caption)
            } else {
                HStack { Text("Unify hues"); Spacer(); Text("Separate hues") }
                    .font(.caption).foregroundStyle(Theme.secondaryText)
            }
        case .saturation:
            slider("Saturation", $edit.grade.saturation, effect: .saturation, range: 0...2, reset: 1, percent: true)
                .disabled(rendered.grade.monochrome)
            Toggle("B&W", isOn: Binding(get: { edit.grade.monochrome }, set: { on in change { $0.grade.monochrome = on } }))
        case .crossover:
            slider("Crossover", $edit.crossover, effect: .crossover)
        }
    }

    private var grainValue: Double {
        edit.texture.grainOverride ?? min(1, (preset?.grain ?? 0) * edit.texture.grainAmount)
    }

    private var haloValue: Double {
        edit.texture.halationOverride ?? min(1, (preset?.halation ?? 0) * edit.texture.halationAmount)
    }

    private var textureEnabled: Bool {
        switch texture {
        case .grain: !edit.disabled.contains(.grain) && grainValue > 0
        case .halation: edit.texture.halationOn && haloValue > 0
        case .bloom: !edit.disabled.contains(.bloom) && edit.bloom > 0
        }
    }

    private func toggleTexture() {
        let enabled = textureEnabled
        switch texture {
        case .grain:
            change {
                if enabled { $0.disabled.insert(.grain) }
                else {
                    $0.disabled.remove(.grain)
                    if grainValue == 0 { $0.texture.grainOverride = 0.35 }
                }
            }
        case .halation:
            change {
                $0.texture.halationOn = !enabled
                if !enabled && haloValue == 0 { $0.texture.halationOverride = 0.4 }
            }
        case .bloom:
            change {
                if enabled { $0.disabled.insert(.bloom) }
                else {
                    $0.disabled.remove(.bloom)
                    if $0.bloom == 0 { $0.bloom = 0.5 }
                }
            }
        }
    }

    @ViewBuilder private var textureControls: some View {
        HStack {
            chips(Texture.allCases, $texture)
            let enabled = textureEnabled
            EffectSwitch(label: texture.rawValue, enabled: enabled) { toggleTexture() }
        }
        switch texture {
        case .grain:
            let size = preset?.adjustments.grainSize ?? 1
            let amount = preset?.grain ?? 0
            slider("Grain Amount", Binding(get: {
                edit.texture.grainOverride ?? min(1, amount * edit.texture.grainAmount)
            }, set: { edit.disabled.remove(.grain); edit.texture.grainOverride = $0 }), range: 0...1, reset: amount, percent: true)
            slider("Grain Size", Binding(get: { edit.texture.grainSize ?? size },
                                         set: { edit.texture.grainSize = $0 }), effect: .grainSize, range: PhotoTexture.sizeRange, reset: size)
        case .halation:
            HStack(spacing: 10) {
                Picker("Kind", selection: Binding(get: { edit.texture.halation },
                                                  set: { kind in change { $0.texture.halation = kind } })) {
                    ForEach(PhotoTexture.Halation.allCases, id: \.self) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented).disabled(!edit.texture.halationOn)
            }
            let amount = preset?.halation ?? 0
            slider("Halation Amount", Binding(get: {
                edit.texture.halationOverride ?? min(1, amount * edit.texture.halationAmount)
            }, set: { edit.texture.halationOverride = $0; edit.texture.halationOn = true }),
                   range: 0...1, reset: amount, percent: true)
                .opacity(edit.texture.halationOn ? 1 : 0.5)
        case .bloom:
            slider("Bloom", Binding(get: { edit.bloom }, set: {
                edit.disabled.remove(.bloom)
                edit.bloom = $0
            }), range: 0...1, percent: true)
        }
    }

    @ViewBuilder private var cropControls: some View {
        HStack {
            chips(CropTool.allCases, $cropTool)
            Button { change { $0.disabled.remove(.crop); $0.crop.clockwise = ($0.crop.clockwise + 1) % 4 } } label: {
                Image(systemName: "rotate.right").frame(width: 38, height: 32)
            }.accessibilityLabel("Rotate clockwise")
            Button("Reset") { change { $0.crop = PhotoCrop(); $0.disabled.remove(.crop) } }.font(.subheadline)
        }
        switch cropTool {
        case .format:
            Picker("Aspect", selection: Binding(get: { edit.crop.aspect },
                                               set: { aspect in change { $0.disabled.remove(.crop); $0.crop.aspect = aspect } })) {
                Text("Original").tag(AspectOption?.none)
                ForEach(AspectOption.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
            }.pickerStyle(.segmented)
            slider("Zoom", $edit.crop.scale, range: 1...4, reset: 1).disabled(edit.disabled.contains(.crop))
        case .position:
            slider("Horizontal", $edit.crop.x).disabled(edit.disabled.contains(.crop))
            slider("Vertical", $edit.crop.y).disabled(edit.disabled.contains(.crop))
        }
    }

    @ViewBuilder private var lookControls: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(editingPresets) { item in
                        PresetCard(preset: item, isSelected: item.id == edit.presetID, thumbnail: thumbnails[item.id]) {
                            guard let preset, item.id != preset.id else { return }
                            change { $0.select(item, replacing: preset) }
                        }
                        .id(item.id)
                        .task(id: thumbnailBase != nil) { await renderThumbnail(item) }
                    }
                }
            }
            .onAppear { proxy.scrollTo(edit.presetID, anchor: .center) }
            .onChange(of: edit.presetID) { _, id in proxy.scrollTo(id, anchor: .center) }
        }.frame(height: 88)
        if arri {
            slider("Crossover", Binding(get: { edit.crossover }, set: {
                edit.disabled.remove(.crossover)
                edit.crossover = $0
            }), range: ArriLook.crossoverRange)
                .disabled(edit.disabled.contains(.look))
        } else {
            strengthSlider
        }
    }

    private func load() async {
        guard !loaded, let record else { return }
        if isVideo {
            initial = model.videoEdit(for: record)
            edit = initial
            loaded = true
            return
        }
        let current = model.preset(id: record.presetID) ?? model.preset(id: PresetCatalog.neutralID) ?? AppModel.importedOriginalPreset
        initial = PhotoEdit(record: record, preset: current)
        initial.presetID = current.id
        edit = initial
        loaded = true
        let url = model.url(.processed, for: record)
        let decoded = await Task.detached(priority: .userInitiated) {
            (ImageDecoding.image(at: url, maxPixels: ImageDecoding.viewerPixels), ImageDecoding.pixelLongSide(at: url))
        }.value
        original = decoded.0
        originalLongSide = decoded.1
        let sourceStart = Diagnostics.now
        source = await model.redevelopSource(for: record)
        Diagnostics.log("editor.source raw=\(record.hasRAW)", since: sourceStart)
        if source == nil { failure = "The original image could not be opened." }
    }

    private func renderPreview(_ key: RenderKey) async {
        guard loaded, let source, let record, let preset = model.preset(id: key.edit.presetID) else { return }
        let snapshot = key.edit
        let orientation = record.orientation
        let scale: Float = key.zoom ? detailScale : 0.35
        // PreviewQueue coalesces EV changes. Decode the same exposure during
        // a drag and after release, including highlight recovery for RAW.
        if snapshot.exposure == 0, scale == 0.35, let referenceBase {
            base = referenceBase
            baseEV = 0
            baseScale = scale
        }
        if base == nil || baseEV != snapshot.exposure || baseScale != scale {
            guard !Task.isCancelled else { return }
            let decodeStart = Diagnostics.now
            let decoded = await Task.detached(priority: .userInitiated) {
                PhotoPipeline.previewBase(source: source, pushPull: snapshot.exposure, aspect: record.photoEditingAspect,
                                          mirror: record.mirrored, scale: scale).map(PreviewFrame.init)
            }.value
            guard !Task.isCancelled else { return }
            guard let decoded else { failure = "Could not decode the photo."; return }
            Diagnostics.log("editor.decode scale=\(scale)", since: decodeStart)
            base = decoded
            baseEV = snapshot.exposure
            baseScale = scale
        }
        guard let base, !Task.isCancelled else { return }
        if baseEV == 0, scale == 0.35, referenceBase == nil { referenceBase = base }
        let look = await model.photoLook(for: preset, edit: snapshot)
        guard !Task.isCancelled else { return }
        let rendered = await worker.draw(base, look: look, orientation: orientation, crop: snapshot.crop, measureHistogram: !key.dragging)
        guard !Task.isCancelled else { return }
        if let rendered {
            preview = rendered.0
            if let measured = rendered.1 { histogram = measured }
        } else {
            failure = "Could not preview this grade."
        }
    }

    /// Compare to the ungraded source at zero EV with the same framing as the current edit.
    private func loadReference() async {
        guard let source, let record else { return }
        let crop = rendered.crop
        if referenceBase == nil {
            let buffer = await Task.detached(priority: .utility) {
                PhotoPipeline.previewBase(source: source, pushPull: 0, aspect: record.photoEditingAspect,
                                          mirror: record.mirrored, scale: 0.35).map(PreviewFrame.init)
            }.value
            guard !Task.isCancelled else { return }
            referenceBase = buffer
        }
        guard let referenceBase else { return }
        let result = await Task.detached(priority: .utility) {
            PhotoPipeline.gradePreview(referenceBase.buffer, look: .identity, orientation: record.orientation, crop: crop)
        }.value
        if !Task.isCancelled { reference = result }
    }

    /// Avoid overlapping full-size GPU renders when a slider produces changes faster than Metal finishes.
    private actor PreviewWorker {
        func draw(_ base: PreviewFrame, look: FilmLook, orientation: DeviceOrientation,
                  crop: PhotoCrop, measureHistogram: Bool) -> (UIImage, Histogram?)? {
            guard !Task.isCancelled,
                  let image = PhotoPipeline.gradePreview(base.buffer, look: look, orientation: orientation, crop: crop),
                  !Task.isCancelled else { return nil }
            return (image, measureHistogram ? RedevelopView.measure(image) : nil)
        }
    }

    /// The histogram of a rendered preview, from its pixels.
    private nonisolated static func measure(_ image: UIImage) -> Histogram? {
        // A zoomed-in render is the same picture at many times the bytes: its histogram is the one already shown.
        guard let cgImage = image.cgImage, cgImage.bitsPerPixel == 32, cgImage.bitsPerComponent == 8,
              cgImage.width * cgImage.height <= 6_000_000,
              let data = cgImage.dataProvider?.data, let bytes = CFDataGetBytePtr(data)
        else { return nil }
        // Little-endian 32-bit pixels are stored blue first; the preview's own format is red first.
        let blueFirst = cgImage.bitmapInfo.contains(.byteOrder32Little)
        // The bytes belong to `data`, which must outlive the count.
        return withExtendedLifetime(data) {
            Histogram.measure(
                pixels: UnsafeRawBufferPointer(start: bytes, count: CFDataGetLength(data)),
                width: cgImage.width,
                height: cgImage.height,
                bytesPerRow: cgImage.bytesPerRow,
                redFirst: !blueFirst
            )
        }
    }

    /// The preview scale at which the photo's long side is about 4000 px, capped at full size.
    private var detailScale: Float {
        guard let longSide = originalLongSide.map(CGFloat.init)
            ?? original.map({ max($0.size.width, $0.size.height) * $0.scale })
        else { return 1 }
        return Float(min(1, max(0.35, 4000 / max(longSide, 1))))
    }

    /// Decode once on opening Looks. Only visible cards ask for a grade.
    private func prepareThumbnails() async {
        guard tab == .looks, thumbnailBase == nil, let source, let record else { return }
        let small = await Task.detached(priority: .utility) {
            PhotoPipeline.previewBase(source: source, pushPull: 0, aspect: record.photoEditingAspect,
                                      mirror: record.mirrored, scale: 0.08).map(PreviewFrame.init)
        }.value
        if !Task.isCancelled { thumbnailBase = small }
    }

    private func renderThumbnail(_ item: Preset) async {
        guard let small = thumbnailBase, let record, thumbnails[item.id] == nil else { return }
        let look = await model.baseLook(for: item).with(grain: false, halation: true)
        guard !Task.isCancelled else { return }
        let image = await Task.detached(priority: .utility) {
            PhotoPipeline.gradePreview(small.buffer, look: look, orientation: record.orientation)
        }.value
        if !Task.isCancelled { thumbnails[item.id] = image }
    }

    private func saveLook() {
        guard let preset else { return }
        let copy = edit.effective().applying(to: preset)
        if let id = model.createPreset(name: newName, base: copy, accentIndex: copy.accentIndex, cover: nil, select: false) {
            savedName = "Saved · " + (model.preset(id: id)?.name ?? newName)
        } else {
            failure = model.alert ?? "Could not save this preset."
        }
    }

    private func save() async {
        guard isVideo || edit != initial else { dismiss(); return }
        guard let record, !isSaving else { return }
        isSaving = true
        let saveStart = Diagnostics.now
        let ok: Bool
        if isVideo { ok = await model.redevelopVideo(record, edit: edit) }
        else { ok = await model.redevelop(record, edit: edit) }
        Diagnostics.log("editor.save video=\(isVideo) success=\(ok)", since: saveStart)
        isSaving = false
        if ok { dismiss() }
        else { failure = model.alert ?? "Could not render the edit." }
    }
}
