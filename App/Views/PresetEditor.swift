import CameraCore
import PhotosUI
import SwiftUI

/// Every change is saved as soon as the control is released.
struct PresetEditorView: View {
    @Environment(AppModel.self) private var model
    let presetID: String
    /// Opens a newly created preset; without it the new preset is only selected.
    var onCreated: ((String) -> Void)?

    /// What the preview shows.
    enum PreviewSource: Equatable {
        case lastPhoto
        case scene
        case picked
    }

    @State private var name = ""
    @State private var muted: [String: Double] = [:]
    @State private var grain = 0.0
    @State private var halation = 0.0
    @State private var previews = PreviewQueue()
    @State private var adjustments = LookAdjustments.neutral
    @State private var loaded = false
    @State private var lut: LUT3D?
    @State private var importSlot: LUTSlot?
    @State private var importing = false
    @State private var busy = false
    @State private var message: String?

    @State private var look: FilmLook?
    @State private var source: PreviewSource = .lastPhoto
    @State private var base: PreviewFrame?
    @State private var graded: UIImage?
    @State private var original: UIImage?
    @State private var showOriginal = false
    @State private var picked: PhotosPickerItem?
    @State private var showNewPreset = false
    @State private var coverItem: PhotosPickerItem?
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    private var isCustom: Bool { current.isCustom }

    private var preset: Preset? { model.preset(id: presetID) }

    /// The preset as stored, or a placeholder while the list is still loading.
    private var current: Preset { model.preset(id: presetID) ?? Preset(id: presetID, name: name, accentIndex: 0) }

    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    var body: some View {
        GeometryReader { geo in
            let angle = model.orientation.current.iconRotation
            let wide = angle != 0
            let w = wide ? geo.size.height : geo.size.width
            let h = wide ? geo.size.width : geo.size.height
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 12))
            VStack(spacing: 8) {
                nameBar
                layout {
                    previewCard
                        .frame(width: wide ? w * 0.48 : w, height: wide ? max(80, h - 68) : min(250, h * 0.36))
                    Group {
                        if isCustom { customControls } else { builtInControls }
                    }
                    .frame(width: wide ? w * 0.52 : w)
                }
            }
            .padding(.top, 8)
            .frame(width: w, height: h)
            .rotationEffect(.degrees(angle))
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadState)
        .task(id: presetID) { await reloadLUT() }
        .task(id: source) { await loadBase() }
        .onChange(of: renderKey, initial: true) { _, _ in previews.submit { await render() } }
        .onDisappear { previews.cancel() }
        .task(id: adjustments.crossover) { await reloadCrossover() }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self) else { return }
                let buffer = await Task.detached(priority: .userInitiated) { PhotoPipeline.previewBase(data: data).map(PreviewFrame.init) }.value
                if let buffer {
                    source = .picked
                    setBase(buffer)
                }
            }
        }
        .onChange(of: coverItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) { model.setCover(data, for: presetID) }
            }
        }
        .onDisappear(perform: save)
        .sheet(isPresented: $showNewPreset) {
            NewPresetSheet(base: current) { id in onCreated?(id) }
        }
        .confirmationDialog("Delete \(current.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                model.deletePreset(id: presetID)
                dismiss()
            }
        }
        .background {
            Color.clear.fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
                guard let slot = importSlot else { return }
                switch result {
                case .success(let url):
                    busy = true
                    Task {
                        message = await model.importLUT(from: url, presetID: presetID, slot: slot)
                        busy = false
                        await reloadLUT()
                    }
                case .failure(let error):
                    message = error.localizedDescription
                }
            }
        }
        .alert("LUT", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private func loadState() {
        guard !loaded, let preset else { return }
        loaded = true
        name = preset.name
        grain = preset.grain
        halation = preset.halation
        adjustments = preset.adjustments
    }

    private var builtInControls: some View {
        ScrollView {
            VStack(spacing: 10) {
                highlightControls
                gradeControls
                grid {
                    continuousTile("LUT strength", value: $adjustments.filmStrength, range: 0 ... 1, reset: LookAdjustments.neutral.filmStrength, canToggle: false) { String(format: "%.0f%%", $0 * 100) }
                    continuousTile("Saturation", value: $adjustments.saturation, range: 0 ... 2, reset: LookAdjustments.neutral.saturation) { String(format: "%.2f×", $0) }

                }
                cardSection
                    .padding(.top, 6)
                Text("Curves shape the bright parts of the image after the LUT. Original keeps the filter unchanged.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                Button { showNewPreset = true } label: {
                    Label("New preset from \(current.name)", systemImage: "plus.square.on.square")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(Capsule().fill(Theme.accent))
                }
                .buttonStyle(PressableStyle())
                .padding(.top, 6)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 30)
        }
        .scrollIndicators(.hidden)
    }

    private var customControls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                highlightControls
                gradeControls
                emulation
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: Preview

    private struct RenderKey: Equatable {
        var adjustments: LookAdjustments
        var grain: Double
        var halation: Double
        var base: ObjectIdentifier?
        var look: ObjectIdentifier?
    }

    private var renderKey: RenderKey {
        RenderKey(
            adjustments: adjustments,
            grain: grain,
            halation: halation,
            base: base.map { ObjectIdentifier($0) },
            look: look.map { ObjectIdentifier($0) }
        )
    }

    private var previewCard: some View {
        ZStack {
            Color(white: 0.06)
            if let shown = showOriginal ? original : graded {
                Image(uiImage: shown)
                    .resizable()
                    .scaledToFit()
                    .transition(.opacity)
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .topLeading) {
            Text(showOriginal ? "ORIGINAL" : "HOLD TO COMPARE")
                .font(.system(size: 10, weight: .bold))
                .tracking(1)
                .foregroundStyle(showOriginal ? Color.black : .white.opacity(0.8))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Capsule().fill(showOriginal ? Theme.accent : Color.black.opacity(0.45)))
                .padding(10)
                .animation(.easeOut(duration: 0.15), value: showOriginal)
        }
        .overlay(alignment: .bottom) { sourceBar.padding(10) }
        .contentShape(Rectangle())
        .onLongPressGesture(minimumDuration: 0.12, maximumDistance: 40, perform: {}, onPressingChanged: { pressing in
            showOriginal = pressing
            if pressing { Haptics.impact(.light) }
        })
        .padding(.horizontal, 16)
    }

    private var sourceBar: some View {
        HStack(spacing: 6) {
            sourceChip("Last photo", active: source == .lastPhoto) { source = .lastPhoto }
            sourceChip("Scene", active: source == .scene) { source = .scene }
            PhotosPicker(selection: $picked, matching: .images) {
                chipLabel(source == .picked ? "Your photo" : "Choose…", active: source == .picked)
            }
            .buttonStyle(PressableStyle())
        }
    }

    private func sourceChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { chipLabel(title, active: active) }
            .buttonStyle(PressableStyle())
    }

    private func chipLabel(_ title: String, active: Bool) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(active ? Color.black : .white)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(Capsule().fill(active ? Theme.accent : Color.black.opacity(0.5)))
            .background(.ultraThinMaterial, in: Capsule())
    }

    private func reloadLUT() async {
        guard let preset = model.preset(id: presetID) else { return }
        let resolved = await model.baseLook(for: preset)
        lut = resolved.lut
        look = resolved
    }

    /// ARRI mixes two LUTs by the Crossover slider, so the preview needs the LUT for the slider's current value.
    private func reloadCrossover() async {
        guard current.hasCrossover, loaded, var preset = model.preset(id: presetID) else { return }
        try? await Task.sleep(for: .milliseconds(60))
        guard !Task.isCancelled else { return }
        preset.adjustments.crossover = adjustments.crossover
        let resolved = await model.baseLook(for: preset)
        guard !Task.isCancelled else { return }
        lut = resolved.lut
        look = resolved
    }

    /// Warm highlights and cool shadows to the right, the reverse to the left, neutral in the middle.
    private var crossoverTile: some View {
        continuousTile("Crossover", value: $adjustments.crossover, range: ArriLook.crossoverRange, reset: 0) { String(format: "%+.2f", $0) }
    }

    /// The newest photo's untouched camera image, or the built-in scene when there is none.
    private func loadBase() async {
        switch source {
        case .picked:
            return
        case .scene:
            let buffer = await Task.detached(priority: .userInitiated) { PhotoPipeline.sampleScene().map(PreviewFrame.init) }.value
            if let buffer { setBase(buffer) }
        case .lastPhoto:
            let record = model.captures.first { $0.kind == .photo }
            let url = record.map { model.fileExists(.original, for: $0) ? model.url(.original, for: $0) : model.url(.processed, for: $0) }
            let buffer = await Task.detached(priority: .userInitiated) { () -> PreviewFrame? in
                if let url, let data = try? Data(contentsOf: url), let buffer = PhotoPipeline.previewBase(data: data) {
                    return PreviewFrame(buffer)
                }
                return PhotoPipeline.sampleScene().map(PreviewFrame.init)
            }.value
            if let buffer { setBase(buffer) }
        }
    }

    private func setBase(_ wrapped: PreviewFrame) {
        base = wrapped
        Task {
            original = await Task.detached(priority: .userInitiated) { PhotoPipeline.gradePreview(wrapped.buffer, look: .identity) }.value
        }
    }

    /// Re-grades the preview. Slider moves restart this task, so only the latest values are drawn.
    private func render() async {
        guard let base, let look else { return }
        guard !Task.isCancelled else { return }
        let live = look.with(grain: grain, halation: halation, adjustments: adjustments)
        let image = await Task.detached(priority: .userInitiated) { PhotoPipeline.gradePreview(base.buffer, look: live) }.value
        guard !Task.isCancelled, let image else { return }
        graded = image
    }

    // MARK: Bars

    private var nameBar: some View {
        HStack(spacing: 12) {
            if let preset {
                PresetSwatch(preset: preset)
                    .frame(width: 40, height: 40)
            }
            if isCustom {
                TextField("Name", text: $name)
                    .font(.system(size: 22, weight: .semibold))
                    .onSubmit(save)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 22, weight: .semibold))
                    Text("BUILT-IN").font(.system(size: 10, weight: .bold)).tracking(1).foregroundStyle(Theme.secondaryText)
                }
                Spacer()
            }
            Button("Reset") {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    muted.removeAll()
                    if isCustom {
                        let pair = adjustments.arriPair
                        adjustments = .neutral
                        adjustments.arriPair = pair
                    } else {
                        model.resetPreset(id: presetID)
                        if let fresh = model.preset(id: presetID) {
                            grain = fresh.grain
                            halation = fresh.halation
                            adjustments = fresh.adjustments
                        }
                    }
                }
                if isCustom { save() }
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(Theme.accent.opacity(0.14)))
            .buttonStyle(PressableStyle())
        }
        .padding(.horizontal, 16)
    }

    private var gradeControls: some View {
        section("Light & Color") {
            grid {
                continuousTile("S-Curve", value: $adjustments.editor.contrast, range: -1...1, reset: 0) { String(format: "%+.2f", $0) }
                continuousTile("Pivot", value: $adjustments.editor.pivot, range: 0.05...0.95, reset: 0.5) { String(format: "%.2f", $0) }
                continuousTile("Shadows", value: $adjustments.editor.shadows, range: -1...1, reset: 0) { String(format: "%+.2f", $0) }
                continuousTile("Highlights", value: $adjustments.editor.highlights, range: -1...1, reset: 0) { String(format: "%+.2f", $0) }
                continuousTile("Black Point", value: $adjustments.editor.blackPoint, range: -1...1, reset: 0) { String(format: "%+.2f", $0) }
                continuousTile("Color Variance", value: $adjustments.editor.variance, range: -1...1, reset: 0) { String(format: "%+.0f", $0 * 100) }
                    .disabled(adjustments.editor.monochrome || adjustments.editor.saturation == 0)
                continuousTile("Bloom", value: $adjustments.bloom, range: 0...1, reset: 0) { String(format: "%.0f%%", $0 * 100) }
                continuousTile("Output chroma", value: $adjustments.editor.saturation, range: 0...2, reset: 1) { String(format: "%.0f%%", $0 * 100) }
                if current.hasCrossover && !model.hasAnyLUT(presetID) { crossoverTile }
            }
            Toggle("B&W", isOn: $adjustments.editor.monochrome)
                .tint(Theme.accent)
                .onChange(of: adjustments.editor.monochrome) { _, _ in save() }
        }
    }

    private var highlightControls: some View {
        section("Highlights") {
            let curves = HighlightCurve.allCases
            chips(curves.map(\.label), selected: curves.firstIndex(of: adjustments.highlightCurve)) { index in
                adjustments.highlightCurve = curves[index]
                save()
            }
        }
    }

    private var emulation: some View {
        VStack(alignment: .leading, spacing: 18) {
            grid {
                continuousTile("Strength", value: $adjustments.filmStrength, range: 0 ... 1, reset: LookAdjustments.neutral.filmStrength, canToggle: false) { String(format: "%.0f%%", $0 * 100) }
                continuousTile("Saturation", value: $adjustments.saturation, range: 0 ... 2, reset: LookAdjustments.neutral.saturation) { String(format: "%.2f×", $0) }
                continuousTile("Hue", value: $adjustments.hue, range: -30 ... 30, reset: LookAdjustments.neutral.hue) { Regulator.hue.format($0) }
            }
            section("Colour chart") {
                ColourChartCard(look: adjustments, lut: lut)
            }
            lutSection
            cardSection
        }
    }

    private var lutSection: some View {
        section("LUTs") {
            VStack(spacing: 10) {
                ForEach(LUTSlot.allCases, id: \.self) { slot in
                    slotRow(slot)
                }
                if busy {
                    ProgressView().tint(Theme.accent)
                }
                Text("3D LUTs in .cube or .lut format. Video falls back to the photo LUT; Apple Log does not.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// The preset's card: colours and an optional photo; custom presets can be deleted here too.
    private var cardSection: some View {
        section("Card") {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 32), spacing: 6)], spacing: 8) {
                    ForEach(PresetCardStyle.all.indices, id: \.self) { index in
                        Button {
                            guard var updated = preset else { return }
                            updated.accentIndex = index
                            model.updatePreset(updated)
                        } label: {
                            Circle()
                                .fill(PresetCardStyle.all[index].gradient)
                                .frame(width: 26, height: 26)
                                .overlay(Circle().strokeBorder(.white, lineWidth: current.accentIndex == index ? 2 : 0))
                        }
                        .buttonStyle(PressableStyle())
                    }
                }
                HStack(spacing: 16) {
                    let hasCover = model.cover(for: presetID) != nil
                    PhotosPicker(selection: $coverItem, matching: .images) {
                        Label(!hasCover ? "Use a photo" : "Change photo", systemImage: "photo")
                    }
                    if hasCover {
                        Button("Remove photo", role: .destructive) { model.setCover(nil, for: presetID) }
                    }
                    Spacer()
                    if isCustom {
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
                .font(.system(size: 15, weight: .semibold))
                .tint(Theme.accent)
            }
        }
    }

    // MARK: Building blocks

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 12, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(Theme.secondaryText)
            content()
        }
    }

    /// Two tiles per row, so every control is on screen without sideways scrolling.
    private func grid<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        LazyVGrid(columns: columns, spacing: 10) { content() }
    }

    /// A sideways row of chips that runs to the screen edges instead of being cut at the padding.
    private func chips(_ titles: [String], selected: Int?, action: @escaping (Int) -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(titles.indices, id: \.self) { index in
                    let isOn = index == selected
                    Button {
                        Haptics.selection()
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { action(index) }
                    } label: {
                        Text(titles[index])
                            .font(.system(size: 14, weight: .semibold))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(isOn ? Theme.accent : Theme.chrome))
                            .foregroundStyle(isOn ? Color.black : .white)
                    }
                    .buttonStyle(PressableStyle())
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.horizontal, -16)
    }

    private func continuousTile(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        reset: Double,
        canToggle: Bool = true,
        format: @escaping (Double) -> String
    ) -> some View {
        DialTile(title: title, valueText: format(value.wrappedValue), enabled: muted[title] == nil, toggle: canToggle ? {
            if let stored = muted.removeValue(forKey: title) { value.wrappedValue = stored }
            else {
                muted[title] = value.wrappedValue
                value.wrappedValue = reset
            }
            save()
        } : nil, reset: {
            muted[title] = nil
            value.wrappedValue = reset
            save()
        }) {
            ResettableSlider(value: value, range: range, reset: reset) { editing in
                if !editing { save() }
            }
            .disabled(muted[title] != nil)
            .opacity(muted[title] == nil ? 1 : 0.35)
        }
    }

    private func slotRow(_ slot: LUTSlot) -> some View {
        let has = model.hasLUT(presetID, slot: slot)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(slot.title)
                Text(has ? "Loaded" : (slot == .video && model.hasLUT(presetID, slot: .photo) ? "Using photo LUT" : "None"))
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryText)
            }
            Spacer()
            Button(has ? "Replace" : "Import") {
                importSlot = slot
                importing = true
            }
            .buttonStyle(.bordered)
            .disabled(busy)
            if has {
                Button(role: .destructive) {
                    model.removeLUT(presetID: presetID, slot: slot)
                    Task { await reloadLUT() }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .disabled(busy)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.chrome.opacity(0.55)))
    }

    private func save() {
        guard loaded, var updated = preset else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.name = trimmed.isEmpty ? updated.name : trimmed
        updated.grain = grain
        updated.halation = halation
        updated.adjustments = adjustments
        guard updated != preset else { return }
        model.updatePreset(updated)
    }
}

/// One control in a strip: a title, the current value, and the slider under them.
struct DialTile<Control: View>: View {
    let title: String
    let valueText: String
    var enabled = true
    var toggle: (() -> Void)?
    /// A double tap on the tile puts the slider back where it starts.
    var reset: (() -> Void)?
    @ViewBuilder let control: () -> Control

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 0) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 0)
                if let toggle { EffectSwitch(label: title, enabled: enabled, toggle: toggle) }
            }
            Text(valueText)
                .font(.system(size: 19, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            control()
                .tint(Theme.accent)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.chrome.opacity(0.55)))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            guard let reset else { return }
            withAnimation(.smooth(duration: 0.25)) { reset() }
            Haptics.impact(.light)
        })
    }
}

/// The colour reference: a grey ramp and coloured patches, drawn through the look as it is now.
struct ColourChartCard: View {
    let look: LookAdjustments
    let lut: LUT3D?

    var body: some View {
        VStack(spacing: 6) {
            ForEach(Array(ColourChart.patches.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 4) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, patch in
                        let graded = ColourChart.grade(patch, look: look, lut: lut)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color(red: graded.x, green: graded.y, blue: graded.z))
                            .aspectRatio(1, contentMode: .fit)
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(white: 0.09)))
    }
}
