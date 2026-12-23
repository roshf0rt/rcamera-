import CameraCore
import PhotosUI
import SwiftUI

/// Shipped palettes double as editable swatches for custom cards.
struct PresetCardStyle {
    let subtitle: String
    let colors: [Color]
    /// Bottom-left to top-right, as in the designs.
    var gradient: LinearGradient {
        LinearGradient(colors: colors, startPoint: .bottomLeading, endPoint: .topTrailing)
    }

    /// In the order of the built-in presets: JaneSu, Carbon, Clear, Drift, Mosaic, Rise, Sienna, Silver, Solstice, Velvet, ARRI.
    static let all: [PresetCardStyle] = [
        PresetCardStyle(subtitle: "Film • Color", colors: hex(0x218DFD, 0x7066D8, 0xF13722)),
        PresetCardStyle(subtitle: "Mono • Contrast", colors: hex(0x33383C, 0x9DA1A0, 0xE0DED5)),
        PresetCardStyle(subtitle: "Clean • Neutral", colors: hex(0xE7E7DD, 0xC5C8BD)),
        PresetCardStyle(subtitle: "Grain • Golden", colors: hex(0x5E8A36, 0xC9D3B0, 0xD2E566)),
        PresetCardStyle(subtitle: "Color • Vivid", colors: hex(0x4058A0, 0x996DA2, 0xEBCB8B)),
        PresetCardStyle(subtitle: "Custom • Color LUT", colors: hex(0x1B3A66, 0x8B82A8, 0xE53B2B)),
        PresetCardStyle(subtitle: "Warm • Film", colors: hex(0xA84B32, 0xE38A50, 0xF2CA8F)),
        PresetCardStyle(subtitle: "Mono • Soft", colors: hex(0x676B6E, 0xC5C7C4, 0xECECE3)),
        PresetCardStyle(subtitle: "Grain • Halation", colors: hex(0x1E5C61, 0x2D5256, 0xEBB0AE)),
        PresetCardStyle(subtitle: "Grain • Cool green", colors: hex(0x008873, 0x85A764, 0xEDBD53)),
        PresetCardStyle(subtitle: "Cine • Crossover", colors: hex(0x1B4F5C, 0x2F8F9D, 0xE3A257)),
        // VideoCollection order. Sampled with luttool profile at packaging time:
        // shadow, foliage, sky, skin, warm light and highlight.
        PresetCardStyle(subtitle: "Warm", colors: hex(0x39312C, 0x4C7420, 0x728EB9, 0xCD7D53, 0xE2983A, 0xD3BDAD)), // video-anji
        PresetCardStyle(subtitle: "Black & White", colors: hex(0x323232, 0x8D8D8D, 0xC1C1C1, 0xBFBFBF, 0xD2D2D2, 0xE7E7E7)), // video-chromadark
        PresetCardStyle(subtitle: "Cyan skies", colors: hex(0x82786E, 0xC7C494, 0xDDDDD2, 0xEBD9BF, 0xF2E0BB, 0xF4EAD8)), // video-fade
        PresetCardStyle(subtitle: "Faded", colors: hex(0x545454, 0xDBC800, 0x97B2D0, 0xCAAA95, 0xD9BB85, 0xD4D4D4)), // video-falsecolour
        PresetCardStyle(subtitle: "Soft · Cyan skies", colors: hex(0x4D4C44, 0x809C60, 0x82B8CD, 0xDEA684, 0xECB56D, 0xD7D6D2)), // video-film03
        PresetCardStyle(subtitle: "Golden skin · Soft", colors: hex(0x3F4346, 0x55794A, 0x81ABC9, 0xC49978, 0xE9BF7F, 0xE2E7E9)), // video-glost
        PresetCardStyle(subtitle: "Warm · Muted", colors: hex(0x463E37, 0x6D9055, 0x9CC0D3, 0xE2B398, 0xF0CE9A, 0xECE9E6)), // video-kodiac
        PresetCardStyle(subtitle: "Teal greens", colors: hex(0x2B3435, 0x45834D, 0x63A8D8, 0xD1A58B, 0xEEC287, 0xF3F3F1)), // video-lectar
        PresetCardStyle(subtitle: "Soft · Matte", colors: hex(0x383939, 0x567643, 0x718EB0, 0xA78570, 0xBA9861, 0xB5B5B5)), // video-natural
        PresetCardStyle(subtitle: "Olive greens", colors: hex(0x7F736B, 0xCECA93, 0xDEE3EB, 0xF3DDC3, 0xF9E5B6, 0xF7F3EE)), // video-pillow
        PresetCardStyle(subtitle: "Teal greens · Cool", colors: hex(0x262D32, 0x3E793D, 0x64A9E8, 0xD0907C, 0xFDAD76, 0xFAFAFB)), // video-sanda
        PresetCardStyle(subtitle: "Rosy skin · Muted", colors: hex(0x464C57, 0x9AA689, 0xABC2DB, 0xCEC6C8, 0xDCD3C7, 0xCDDBE5)), // video-tyrel
        PresetCardStyle(subtitle: "Golden skin · Warm", colors: hex(0x64574E, 0xA2BB6A, 0xC7D1E0, 0xE5CCB1, 0xEED9A4, 0xEAE6E3)), // video-verva
        PresetCardStyle(subtitle: "Teal greens", colors: hex(0x4E4E4F, 0x5F8F69, 0x77B5D9, 0xC7A7A1, 0xDAC09B, 0xD5DEE5)), // video-alpina
        PresetCardStyle(subtitle: "Golden skin", colors: hex(0x262C29, 0x819F35, 0x1CB1D0, 0xC19859, 0xE6AB13, 0xEFF0EF)), // video-mellow
        PresetCardStyle(subtitle: "Black & White", colors: hex(0x2D2D2D, 0x7B7B7B, 0xB9B9B9, 0xB7B7B7, 0xD8D8D8, 0xFEFEFE)), // video-monobw
        PresetCardStyle(subtitle: "Warm", colors: hex(0x483C33, 0x687547, 0x808FA2, 0xCC9166, 0xEEB676, 0xF5DDC7)), // video-tamaris
        PresetCardStyle(subtitle: "Cool", colors: hex(0x2E3237, 0x486C45, 0x7B9FC9, 0xB7917D, 0xEEB273, 0xD5E3ED)), // video-wallis
        PresetCardStyle(subtitle: "Vivid · Punchy", colors: hex(0x171717, 0x008F00, 0x00E3FF, 0xFFAF65, 0xFFF100, 0xFFFFFF)), // video-base-sdr
        PresetCardStyle(subtitle: "Matte", colors: hex(0x1C1C1C, 0x386425, 0x5D91AB, 0xA88262, 0xAFA04B, 0xA9A9A9)), // video-base-hdr
        PresetCardStyle(subtitle: "Cool · Teal greens", colors: hex(0x0F2026, 0x184331, 0x207192, 0x876335, 0xCD8D26, 0xCCECBA)), // video-ivakin-cabinet
        PresetCardStyle(subtitle: "Vivid · Soft", colors: hex(0x444D56, 0x438344, 0x149CD5, 0xD89874, 0xEEA21C, 0xE0E4DE)), // video-ivakin-film2
        PresetCardStyle(subtitle: "Warm shadows", colors: hex(0x473D34, 0x527B2C, 0x5B91DA, 0xCD916E, 0xECA844, 0xEEEFF1)), // video-ivakin-baby-day
        PresetCardStyle(subtitle: "Teal & Orange", colors: hex(0x2E3235, 0x78842C, 0x6FBCC6, 0xE7B888, 0xFFE79A, 0xFEFED9)), // video-ivakin-baby-night
        PresetCardStyle(subtitle: "Cool · Teal greens", colors: hex(0x09364E, 0x046E59, 0x049CBF, 0xEFCB98, 0xFEF3AE, 0xF1FFE4)), // video-ivakin-lut
        PresetCardStyle(subtitle: "Vivid · Green tint", colors: hex(0x1A2428, 0x295F17, 0x318DB8, 0xBF7445, 0xFAAF53, 0xE9EBCA)), // video-ivakin-osen
        PresetCardStyle(subtitle: "Warm highlights", colors: hex(0x192C28, 0x12581B, 0x025A7B, 0xBE834A, 0xC38914, 0xE6D8B9)), // video-ivakin-sup8
        PresetCardStyle(subtitle: "Soft · Matte", colors: hex(0x3E3732, 0x526939, 0x5877AB, 0x9D6E59, 0xB17B4A, 0xB1B1B3)), // video-ivakin-vision3
    ]

    static func of(_ preset: Preset) -> PresetCardStyle {
        all[((preset.accentIndex % all.count) + all.count) % all.count]
    }

    /// What the preset is: a built-in keeps its own description whatever colours its card is given.
    static func subtitle(of preset: Preset) -> String {
        if preset.isCustom { return "My preset" }
        if let index = VideoCollection.ids.firstIndex(of: preset.id) {
            return all[PresetCatalog.classicCount + index].subtitle
        }
        let number = Int(preset.id.replacingOccurrences(of: "preset-", with: "")) ?? 0
        return all.indices.contains(number - 1) ? all[number - 1].subtitle : of(preset).subtitle
    }

    private static func hex(_ values: UInt32...) -> [Color] {
        values.map { rgb in
            Color(.sRGB, red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
        }
    }
}

/// The horizontal row of preset cards shown above the shutter.
struct PresetPicker: View {
    @Environment(AppModel.self) private var model
    /// Opens the editor for a preset, from the long-press menu.
    var onEdit: (String) -> Void = { _ in }
    /// Opens the new-preset sheet, from scratch (nil) or based on a preset.
    var onCreate: (Preset?) -> Void = { _ in }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(model.visiblePresets) { preset in
                        PresetCard(preset: preset, isSelected: preset.id == model.selectedPreset.id) {
                            model.selectPreset(preset.id)
                        }
                        .id(preset.id)
                        .contextMenu {
                            Button { onEdit(preset.id) } label: {
                                Label(preset.isCustom ? "Edit" : "Highlights & look", systemImage: "slider.horizontal.3")
                            }
                            Button { onCreate(preset) } label: {
                                Label("New preset from this", systemImage: "plus.square.on.square")
                            }
                            if preset.isCustom {
                                if let url = model.exportPreset(id: preset.id) {
                                    ShareLink(item: url) {
                                        Label("Share", systemImage: "square.and.arrow.up")
                                    }
                                }
                                Button(role: .destructive) { model.deletePreset(id: preset.id) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    Button { onCreate(nil) } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "plus").font(.system(size: 20, weight: .semibold))
                            Text("New").font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 84, height: PresetCard.height)
                        .background(RoundedRectangle(cornerRadius: PresetCard.corner, style: .continuous).fill(Color(white: 0.08)))
                    }
                    .buttonStyle(PressableStyle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
            }
            .onAppear { proxy.scrollTo(model.selectedPreset.id, anchor: .center) }
        }
        .frame(height: PresetCard.height + 8)
    }
}

/// A photo cover or a row of reference colours, with a consistent selection ring.
struct PresetCard: View {
    static let width: CGFloat = 138
    static let height: CGFloat = 84
    static let corner: CGFloat = 18

    let preset: Preset
    let isSelected: Bool
    var thumbnail: UIImage?
    let action: () -> Void
    @Environment(AppModel.self) private var model

    private var style: PresetCardStyle { PresetCardStyle.of(preset) }
    /// The redevelop thumbnail, or the photo the user chose for the card.
    private var picture: UIImage? { thumbnail ?? model.cover(for: preset.id) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.corner, style: .continuous) }
    private var foreground: Color { .white }

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topLeading) {
                background
                VStack(alignment: .leading, spacing: 3) {
                    Text(PresetCardStyle.subtitle(of: preset))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isSelected ? Theme.accent : foreground.opacity(0.75))
                        .lineLimit(1)
                    Text(preset.name)
                        .font(.system(size: 22, weight: .semibold))
                        .tracking(-0.5)
                        .foregroundStyle(foreground)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Spacer(minLength: 0)
                    if picture == nil {
                        HStack(spacing: 2) {
                            ForEach(style.colors.indices, id: \.self) { index in
                                style.colors[index]
                            }
                        }
                        .frame(height: 13)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 9)
            }
            .frame(width: Self.width, height: Self.height)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(isSelected ? Theme.accent : Color.white.opacity(0.08), lineWidth: isSelected ? 2 : 1)
            }
            .contentShape(shape)
            .animation(.easeInOut(duration: 0.16), value: isSelected)
        }
        .buttonStyle(.plain)
        .haptic(.selection, trigger: isSelected)
        .accessibilityLabel("\(preset.name), \(PresetCardStyle.subtitle(of: preset))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var background: some View {
        if let picture {
            Image(uiImage: picture)
                .resizable()
                .scaledToFill()
                .frame(width: Self.width, height: Self.height)
                .clipped()
            LinearGradient(colors: [.black.opacity(0.82), .black.opacity(0.4), .clear], startPoint: .top, endPoint: .bottom)
        } else {
            shape.fill(Color(white: 0.06))
            shape.fill(style.gradient).opacity(isSelected ? 0.30 : 0.12)
        }
    }
}

/// A small square of the preset's card: its photo if it has one, otherwise its colours. For lists and the
/// camera's preset button.
struct PresetSwatch: View {
    @Environment(AppModel.self) private var model
    let preset: Preset
    var corner: CGFloat = 8

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        if let cover = model.cover(for: preset.id) {
            Color.clear
                .overlay { Image(uiImage: cover).resizable().scaledToFill() }
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom))
                .clipShape(shape)
        } else {
            shape.fill(PresetCardStyle.of(preset).gradient)
        }
    }
}

/// The sheet for a new custom preset: a name, what it starts from (nothing, or one of the presets with
/// its LUTs), and its card: one of the card designs, or a photo.
struct NewPresetSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// Preselected starting point; nil starts from scratch.
    let base: Preset?
    /// Called with the new preset's id, so the caller can open its editor.
    let created: (String) -> Void

    @State private var name = ""
    @State private var baseID: String?
    @State private var accentIndex = 0
    @State private var coverItem: PhotosPickerItem?
    @State private var coverData: Data?
    @State private var coverImage: UIImage?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    preview
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)

                    TextField("Preset name", text: $name)
                        .font(.system(size: 22, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.chrome.opacity(0.6)))

                    section("Start from") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                startCard(nil)
                                ForEach(model.visiblePresets) { preset in startCard(preset) }
                            }
                            .padding(.horizontal, 16)
                        }
                        .padding(.horizontal, -16)
                        Text(baseID == nil
                             ? "An empty look: no LUT, no grain, every regulator neutral."
                             : "A copy of this preset's look and LUTs. Every regulator is yours to change.")
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryText)
                    }

                    section("Card") {
                        HStack(spacing: 10) {
                            ForEach(PresetCardStyle.all.indices, id: \.self) { index in
                                Button {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { accentIndex = index }
                                } label: {
                                    Circle()
                                        .fill(PresetCardStyle.all[index].gradient)
                                        .frame(width: 26, height: 26)
                                        .overlay(Circle().strokeBorder(.white, lineWidth: accentIndex == index && coverImage == nil ? 2 : 0))
                                }
                                .buttonStyle(PressableStyle())
                            }
                        }
                        HStack(spacing: 10) {
                            PhotosPicker(selection: $coverItem, matching: .images) {
                                Label(coverImage == nil ? "Use a photo" : "Change photo", systemImage: "photo")
                                    .font(.system(size: 15, weight: .semibold))
                            }
                            if coverImage != nil {
                                Button("Remove photo", role: .destructive) {
                                    withAnimation { coverImage = nil; coverData = nil; coverItem = nil }
                                }
                                .font(.system(size: 15, weight: .semibold))
                            }
                        }
                        .tint(Theme.accent)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 30)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("New preset")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        let source = baseID.flatMap { model.preset(id: $0) }
                        if let id = model.createPreset(name: name, base: source, accentIndex: accentIndex, cover: coverData) {
                            dismiss()
                            created(id)
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                guard name.isEmpty else { return }
                baseID = base?.id
                accentIndex = base?.accentIndex ?? 0
                name = base.map { "\($0.name) Custom" } ?? ""
            }
            .onChange(of: coverItem) { _, item in
                guard let item else { return }
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return }
                    withAnimation { coverData = data; coverImage = image }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }

    /// The card as it will look in the picker.
    private var preview: some View {
        let draft = Preset(id: PresetCatalog.customPrefix + "draft", name: name.isEmpty ? "New Preset" : name, accentIndex: accentIndex)
        return PresetCard(preset: draft, isSelected: true, thumbnail: coverImage) {}
            .scaleEffect(1.25)
            .padding(.vertical, 12)
            .allowsHitTesting(false)
    }

    private func startCard(_ preset: Preset?) -> some View {
        let isOn = baseID == preset?.id
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                baseID = preset?.id
                if let preset, coverImage == nil { accentIndex = preset.accentIndex }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if let preset {
                        PresetSwatch(preset: preset, corner: 12)
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.35), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                            .overlay(Image(systemName: "plus").font(.system(size: 18, weight: .semibold)).foregroundStyle(.white.opacity(0.7)))
                    }
                }
                .frame(width: 74, height: 52)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(isOn ? Theme.accent : .clear, lineWidth: 2))
                Text(preset?.name ?? "Blank")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isOn ? Theme.accent : .white.opacity(0.8))
                    .lineLimit(1)
                    .frame(width: 74, alignment: .leading)
            }
        }
        .buttonStyle(PressableStyle())
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 12, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(Theme.secondaryText)
            content()
        }
    }
}
