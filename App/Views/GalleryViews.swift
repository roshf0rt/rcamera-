import AVKit
import CameraCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

extension CaptureRecord {
    /// Everything Redevelop can change about a capture's picture. Views reload the picture when it changes, so a
    /// new grain, halation or shadows setting shows at once, not only a new preset or push/pull.
    var lookKey: String {
        "\(disabledEffects.map(\.rawValue).sorted())|\(presetID)|\(evPushPull)|\(grainLevel)|\(halationLevel)|\(shadowLift)|\(texture.map { "\($0)" } ?? "")|\(crossover ?? 0)"
            + "|\(String(describing: editorGrade))|\(crop)|\(lutStrength ?? -1)|\(glow ?? -1)|\(String(describing: videoTrim))|\(videoInput.rawValue)"
    }
}

enum ThumbnailCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        // About 600 px thumbnails at 1.4 MB each decoded: a few hundred, then the oldest go.
        cache.countLimit = 300
        return cache
    }()

    static func load(url: URL, version: String) async -> UIImage? {
        let key = "\(url.path)|\(version)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        // Decoded here, off the main thread, so scrolling never waits for a JPEG.
        let image = await Task.detached(priority: .userInitiated) {
            ImageDecoding.image(at: url, maxPixels: ImageDecoding.thumbnailPixels)
        }.value
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}

struct CaptureThumbnail: View {
    @Environment(AppModel.self) private var model
    let record: CaptureRecord
    @State private var image: UIImage?

    var body: some View {
        // Filled, the picture overflows a square cell; clipping only hides the overflow, it still takes touches,
        // and a tap low on one cell opened the photo under it. The cell's own rectangle is the only touch area.
        Color(white: 0.12)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .task(id: "\(record.id)-\(record.lookKey)") {
                image = await ThumbnailCache.load(
                    url: model.url(.thumbnail, for: record),
                    version: record.lookKey
                )
            }
    }
}

struct GalleryView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?
    /// The capture waiting for the delete confirmation, set from the long-press menu.
    @State private var pendingDelete: CaptureRecord?
    /// How far the library is pulled down to close it; the camera shows through behind.
    @State private var pullDown: CGFloat = 0
    /// The grid is scrolled to its top, so a downward drag closes instead of scrolling.
    @State private var atTop = true
    /// Several captures being picked for sharing, favouriting or deleting.
    @State private var isSelecting = false
    @State private var picked: Set<UUID> = []
    @State private var confirmDeletePicked = false
    @State private var pickingFile = false
    @State private var videoFile = false
    @State private var importedVideo: CaptureRecord?
    @State private var pickingRAWPhoto = false
    @State private var rawPhoto: PhotosPickerItem?
    @State private var pickingVideo = false
    @State private var videoItem: PhotosPickerItem?
    @State private var importingMedia = false
    @State private var importError: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 3)

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                    .opacity(1 - min(pullDown / geo.size.height, 1) * 0.9)
                    .ignoresSafeArea()
                library
                    .allowsHitTesting(selection == nil)
                    .clipShape(RoundedRectangle(cornerRadius: min(pullDown / 3, 38), style: .continuous))
                    .scaleEffect(1 - min(pullDown / geo.size.height, 1) * 0.12, anchor: .top)
                    .offset(y: pullDown)
                    .simultaneousGesture(pullToClose(height: geo.size.height), including: selection == nil && !isSelecting ? .all : .subviews)
                viewer
            }
        }
        .presentationBackground(.clear)
        .preferredColorScheme(.dark)
        .fullScreenCover(item: $importedVideo) { record in
            RedevelopView(recordID: record.id)
        }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: videoFile ? [.movie] : [.rawImage]) { result in
            if videoFile {
                Task {
                    await importMovie {
                        let source = try result.get()
                        return try await Task.detached(priority: .userInitiated) {
                            let scoped = source.startAccessingSecurityScopedResource()
                            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                            return try MovieTransfer.temporaryCopy(of: source)
                        }.value
                    }
                }
                return
            }
            Task {
                await importRAW {
                    let url = try result.get()
                    return try await Task.detached(priority: .userInitiated) {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try Data(contentsOf: url)
                    }.value
                }
            }
        }
        .photosPicker(isPresented: $pickingRAWPhoto, selection: $rawPhoto, matching: .images, preferredItemEncoding: .current)
        .onChange(of: rawPhoto) { _, item in
            guard let item else { return }
            rawPhoto = nil
            Task {
                await importRAW {
                    guard let photo = try await item.loadTransferable(type: RAWPhotoTransfer.self) else {
                        throw RAWPhotoImportError.unavailableInPhotos
                    }
                    return photo.data
                }
            }
        }
        .photosPicker(isPresented: $pickingVideo, selection: $videoItem, matching: .videos, preferredItemEncoding: .current)
        .onChange(of: videoItem) { _, item in
            guard let item, !importingMedia else { return }
            videoItem = nil
            Task {
                await importMovie {
                    guard let movie = try await item.loadTransferable(type: MovieTransfer.self) else {
                        throw VideoRedeveloper.Failure.cannotRead
                    }
                    return movie
                }
            }
        }
        .alert("Import", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(importError ?? "") }
    }

    private func importMovie(_ load: () async throws -> MovieTransfer) async {
        guard !importingMedia else { return }
        importingMedia = true
        defer { importingMedia = false }
        do {
            let movie = try await load()
            importedVideo = try await model.importVideo(movie.url)
        } catch { importError = error.localizedDescription }
    }

    private func importRAW(_ load: () async throws -> Data) async {
        guard !importingMedia else { return }
        importingMedia = true
        defer { importingMedia = false }
        do {
            let data = try await load()
            let id = try await model.importRAWPhoto(data)
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) { selection = id }
        } catch {
            importError = error.localizedDescription
        }
    }

    /// Dragging down from the top of the grid (or anywhere when it is empty) slides the library away.
    private func pullToClose(height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                let dy = value.translation.height
                guard pullDown > 0 || (atTop && dy > 0 && dy > abs(value.translation.width) * 1.2) else { return }
                pullDown = max(0, dy)
            }
            .onEnded { value in
                guard pullDown > 0 else { return }
                if pullDown > 130 || value.predictedEndTranslation.height > 420 {
                    withAnimation(.easeIn(duration: 0.22)) { pullDown = height }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(220))
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) { dismiss() }
                    }
                } else {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { pullDown = 0 }
                }
            }
    }

    @ViewBuilder
    private var viewer: some View {
        ZStack {
            if let id = selection {
                CaptureViewer(startID: id) {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.9)) { selection = nil }
                }
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.94)),
                    removal: .opacity
                ))
                .zIndex(1)
            }
        }
    }

    private var library: some View {
        NavigationStack {
            Group {
                if model.captures.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle.angled").font(.system(size: 38))
                        Text("No captures yet").font(.headline)
                    }
                    .foregroundStyle(Theme.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        GeometryReader { marker in
                            Color.clear.preference(key: GridTopKey.self, value: marker.frame(in: .named("libraryScroll")).minY)
                        }
                        .frame(height: 0)
                        LazyVGrid(columns: columns, spacing: 3) {
                            ForEach(model.captures) { record in
                                Button {
                                    if isSelecting {
                                        if picked.contains(record.id) { picked.remove(record.id) } else { picked.insert(record.id) }
                                    } else {
                                        withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) { selection = record.id }
                                    }
                                } label: {
                                    Color.clear
                                        .aspectRatio(1, contentMode: .fit)
                                        .overlay { CaptureThumbnail(record: record) }
                                        .overlay { if picked.contains(record.id) { Color.black.opacity(0.35) } }
                                        .overlay(alignment: .bottomLeading) { badges(for: record) }
                                        .overlay(alignment: .topTrailing) { if isSelecting { pickMark(picked.contains(record.id)) } }
                                        .clipped()
                                        .contentShape(Rectangle())
                                        .contentShape(.contextMenuPreview, Rectangle())
                                }
                                .buttonStyle(PressableStyle(scale: 0.96))
                                .contextMenu {
                                    Button { model.toggleFavorite(record) } label: {
                                        Label(record.isFavorite ? "Unfavorite" : "Favorite", systemImage: record.isFavorite ? "heart.slash" : "heart")
                                    }
                                    ShareLink(item: model.shareURL(for: record)) {
                                        Label("Share", systemImage: "square.and.arrow.up")
                                    }
                                    Button(role: .destructive) { pendingDelete = record } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                    .coordinateSpace(name: "libraryScroll")
                    .onPreferenceChange(GridTopKey.self) { top in atTop = top >= -2 }
                }
            }
            .background(Color.black)
            .confirmationDialog(
                "Delete this capture?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let record = pendingDelete { model.delete(record) }
                    pendingDelete = nil
                }
            }
            .confirmationDialog(
                "Delete \(picked.count) \(picked.count == 1 ? "capture" : "captures")?",
                isPresented: $confirmDeletePicked,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { deletePicked() }
            }
            .navigationTitle(isSelecting ? (picked.isEmpty ? "Select items" : "\(picked.count) selected") : "Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if isSelecting {
                        Button("Cancel") { endSelecting() }
                    } else {
                        Button { dismiss() } label: { Image(systemName: "chevron.down") }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if isSelecting {
                        Button(picked.count == model.captures.count ? "None" : "All") {
                            picked = picked.count == model.captures.count ? [] : Set(model.captures.map(\.id))
                        }
                    } else if !model.captures.isEmpty {
                        Button("Select") { isSelecting = true }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !isSelecting { rawImportMenu }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    if isSelecting {
                        ShareLink(items: pickedRecords.map { model.shareURL(for: $0) }) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .disabled(picked.isEmpty)
                        Spacer()
                        Button { favoritePicked() } label: {
                            Image(systemName: pickedRecords.allSatisfy(\.isFavorite) && !picked.isEmpty ? "heart.slash" : "heart")
                        }
                        .disabled(picked.isEmpty)
                        Spacer()
                        Button(role: .destructive) { confirmDeletePicked = true } label: { Image(systemName: "trash") }
                            .disabled(picked.isEmpty)
                    }
                }
            }
        }
    }

    private var rawImportMenu: some View {
        Menu {
            Button { videoFile = false; pickingFile = true } label: { Label("RAW from Files", systemImage: "folder") }
            Button { pickingRAWPhoto = true } label: { Label("RAW from Photos", systemImage: "photo.on.rectangle") }
            Button { videoFile = true; pickingFile = true } label: { Label("Video from Files", systemImage: "folder") }
            Button { pickingVideo = true } label: { Label("Video from Photos", systemImage: "film") }
        } label: {
            if importingMedia { ProgressView() }
            else { Image(systemName: "plus") }
        }
        .accessibilityLabel("Import RAW or video")
        .disabled(importingMedia)
    }

    private var pickedRecords: [CaptureRecord] { model.captures.filter { picked.contains($0.id) } }

    private func endSelecting() {
        isSelecting = false
        picked = []
    }

    private func deletePicked() {
        for record in pickedRecords { model.delete(record) }
        endSelecting()
    }

    /// Favourites them all, or when they all already are, takes the heart away.
    private func favoritePicked() {
        let records = pickedRecords
        let make = !records.allSatisfy(\.isFavorite)
        for record in records where record.isFavorite != make { model.toggleFavorite(record) }
    }

    private func pickMark(_ on: Bool) -> some View {
        ZStack {
            Circle().fill(on ? Theme.accent : Color.black.opacity(0.35))
            Circle().strokeBorder(.white, lineWidth: 1.5)
            if on { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.black) }
        }
        .frame(width: 22, height: 22)
        .padding(6)
    }

    private struct GridTopKey: PreferenceKey {
        static let defaultValue: CGFloat = 0
        static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
    }

    private func badges(for record: CaptureRecord) -> some View {
        HStack(spacing: 4) {
            if record.kind == .video { Image(systemName: "video.fill") }
            if record.isFavorite { Image(systemName: "heart.fill") }
            if let progress = model.videoProgress[record.id] {
                Text("\(Int(progress * 100))%").font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.white)
        .shadow(radius: 2)
        .padding(6)
    }
}

/// The full-screen viewer over the library. Captures page sideways; dragging down shrinks the photo and
/// fades the black behind it, and letting go past the threshold closes the viewer, like Photos.
struct CaptureViewer: View {
    @Environment(AppModel.self) private var model
    let close: () -> Void
    @State private var current: UUID
    @State private var swipe = GallerySwipe()
    @GestureState private var tracking = false
    @State private var zoomedID: UUID?

    init(startID: UUID, close: @escaping () -> Void) {
        _current = State(initialValue: startID)
        self.close = close
    }

    @State private var showRedevelop = false
    /// Clips whose picture is wider than tall as it is shown, found by their pages.
    @State private var wideClips: Set<UUID> = []
    /// The full-screen landscape view was dismissed; it comes back when the phone is turned again.
    @State private var landscapeDismissed = false
    @State private var confirmDelete = false

    private var record: CaptureRecord? { model.captures.first { $0.id == current } }

    /// A wide clip shown while the phone is held sideways fills the screen turned to match, as in Kino, so the
    /// clip is seen the size the phone is held, graded as it is while redeveloping (the panel waits in the portrait
    /// layout). Zero when it stays in the portrait layout.
    private var landscapeTurn: Double {
        guard let record, record.kind == .video, wideClips.contains(record.id), !landscapeDismissed else { return 0 }
        return model.orientation.current.iconRotation
    }

    var body: some View {
        let progress = min(swipe.y / 320, 1)
        let chromeOpacity: Double = 1 - min(1, Double(progress) * 2.5)
        ZStack {
            Color.black.opacity(Double(1 - progress)).ignoresSafeArea()

            GeometryReader { geo in
                if let index = model.captures.firstIndex(where: { $0.id == current }) {
                    pages(index: index, size: geo.size)
                }
            }
            .ignoresSafeArea()
            .offset(y: swipe.y)
            .scaleEffect(1 - 0.25 * progress)

            if let record, landscapeTurn == 0 {
                chrome(record)
                    .opacity(chromeOpacity)
            }
            if landscapeTurn != 0 { landscapeChrome }
        }
        .onChange(of: tracking) { _, active in
            // A system interruption or a competing pinch can cancel a drag without onEnded.
            if !active && swipe.axis != nil { settleSwipe() }
        }
        .onChange(of: current) { _, _ in
            zoomedID = nil
            landscapeDismissed = false
        }
        .onChange(of: model.orientation.current) { landscapeDismissed = false }

        .onChange(of: model.captures.map(\.id)) { old, ids in
            guard !ids.isEmpty else { close(); return }
            if !ids.contains(current) {
                current = ids[min(old.firstIndex(of: current) ?? 0, ids.count - 1)]
            }
        }
        .haptic(.selection, trigger: current)
        .fullScreenCover(isPresented: $showRedevelop) {
            if let record { RedevelopView(recordID: record.id) }
        }
        .confirmationDialog("Delete this capture?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { deleteCurrent() }
        }
    }

    /// What stays over a clip shown full screen: a Dismiss pill in the corner, turned with the picture.
    private var landscapeChrome: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                Color.clear
                Button {
                    withAnimation(.smooth(duration: 0.3)) { landscapeDismissed = true }
                } label: {
                    Text("Dismiss")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 38)
                        .background(Capsule().fill(Color.black.opacity(0.45)).background(.ultraThinMaterial, in: Capsule()))
                }
                .buttonStyle(PressableStyle())
                .padding(.top, 14)
                .padding(.trailing, 16)
            }
            .frame(width: geo.size.height, height: geo.size.width)
            .rotationEffect(.degrees(landscapeTurn))
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .ignoresSafeArea()
        .transition(.opacity)
    }

    /// One drag drives paging and dismissal. Only the neighbours need decoded images.
    private func pages(index: Int, size: CGSize) -> some View {
        let captures = model.captures
        let range = max(0, index - 1)..<min(captures.count, index + 2)
        return ZStack {
            ForEach(Array(captures[range].enumerated()), id: \.element.id) { offset, item in
                let selected = item.id == current
                let step = range.lowerBound + offset - index
                CapturePage(
                    record: item,
                    isCurrent: selected,
                    editing: showRedevelop,
                    turn: selected ? landscapeTurn : 0,
                    reportShape: { wide in
                        if wide { wideClips.insert(item.id) } else { wideClips.remove(item.id) }
                    },
                    zoomedID: $zoomedID,
                    askDelete: { confirmDelete = true }
                )
                .frame(width: size.width, height: size.height)
                .clipped()
                .contentShape(Rectangle())
                .allowsHitTesting(selected)
                .accessibilityHidden(!selected)
                .offset(x: CGFloat(step) * size.width + swipe.x)
                .transition(.identity)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .contentShape(Rectangle())
        .simultaneousGesture(pageDrag(size: size))
        .accessibilityScrollAction { direction in
            guard zoomedID != current, landscapeTurn == 0 else { return }
            switch direction {
            case .leading: settleSwipe(to: index + 1)
            case .trailing: settleSwipe(to: index - 1)
            default: break
            }
        }
    }

    private func pageDrag(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($tracking) { _, active, _ in active = true }
            .onChanged { value in
                guard let index = model.captures.firstIndex(where: { $0.id == current }) else { return }
                // Leave the player's transport bar free for scrubbing.
                let transport = record?.kind == .video && value.startLocation.y > size.height - 155
                swipe.update(translation: value.translation, width: size.width, index: index,
                             count: model.captures.count,
                             blocked: zoomedID == current || landscapeTurn != 0 || transport)
            }
            .onEnded { value in
                guard zoomedID != current, landscapeTurn == 0,
                      let index = model.captures.firstIndex(where: { $0.id == current })
                else { settleSwipe(); return }
                switch swipe.end(predicted: value.predictedEndTranslation, width: size.width,
                                 index: index, count: model.captures.count) {
                case .page(let next): settleSwipe(to: next)
                case .stay: settleSwipe()
                case .dismiss:
                    Haptics.impact(.light)
                    close()
                }
            }
    }

    private func settleSwipe(to index: Int? = nil) {
        withAnimation(.snappy(duration: 0.26)) {
            if let index, model.captures.indices.contains(index) { current = model.captures[index].id }
            swipe = GallerySwipe()
        }
    }

    /// Deletes the shown capture and moves to its neighbour, or closes when it was the last one.
    private func deleteCurrent() {
        guard let record else { return }
        let all = model.captures
        let index = all.firstIndex { $0.id == record.id } ?? 0
        let neighbour = all.indices.contains(index + 1) ? all[index + 1].id : (index > 0 ? all[index - 1].id : nil)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            model.delete(record)
            if let neighbour { current = neighbour }
        }
        if neighbour == nil { close() }
    }

    private func chrome(_ record: CaptureRecord) -> some View {
        VStack(spacing: 0) {
            header(record)
            HStack {
                Text(badge(for: record))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.black.opacity(0.45)).background(.ultraThinMaterial, in: Capsule()))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 4)
            Spacer(minLength: 0)
            bottomBar(record)
        }
    }

    private func header(_ record: CaptureRecord) -> some View {
        HStack {
            Button(action: close) {
                Image(systemName: "chevron.down").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44)
            }
            .buttonStyle(PressableStyle())
            Spacer()
            VStack(spacing: 2) {
                if let place = record.placeName {
                    Text(place)
                }
                Text(Self.dateText(record.date))
            }
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(.white.opacity(0.75))
            Spacer()
            ShareLink(item: model.shareURL(for: record)) {
                Image(systemName: "square.and.arrow.up").font(.system(size: 20)).frame(width: 44, height: 44)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private func bottomBar(_ record: CaptureRecord) -> some View {
        HStack {
            Button { model.toggleFavorite(record) } label: {
                Image(systemName: record.isFavorite ? "heart.fill" : "heart")
                    .font(.system(size: 24))
                    .frame(width: 52, height: 52)
                    .contentTransition(.symbolEffect(.replace))
            }
            .foregroundStyle(record.isFavorite ? Theme.accent : .white)
            .buttonStyle(PressableStyle())
            .haptic(.impact(weight: .light), trigger: record.isFavorite)
            Spacer()
            if model.canRedevelop(record) {
                Button {
                    showRedevelop = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "square.stack.3d.up.fill")
                        Text("Redevelop").font(.system(size: 18, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .frame(height: 52)
                    .background(Capsule().fill(Color.black.opacity(0.45)).background(.ultraThinMaterial, in: Capsule()))
                }
                .buttonStyle(PressableStyle())
            }
            Spacer()
            Button { confirmDelete = true } label: {
                Image(systemName: "trash").font(.system(size: 22)).frame(width: 52, height: 52)
            }
            .foregroundStyle(.white)
            .buttonStyle(PressableStyle())
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private func badge(for record: CaptureRecord) -> String {
        if record.kind == .video { return "VIDEO" }
        return record.hasRAW ? "RAW + HEIC" : "HEIC"
    }

    static func dateText(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "Today, \(time)" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday, \(time)" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// One capture in the viewer. The photo loads when the page comes near; video plays only on the shown page.
private struct CapturePage: View {
    @Environment(AppModel.self) private var model
    let record: CaptureRecord
    let isCurrent: Bool
    let editing: Bool
    /// Degrees the clip is turned to fill the screen while the phone is held sideways; 0 for the portrait layout.
    let turn: Double
    /// Tells the viewer whether the clip is wider than tall as shown.
    let reportShape: (Bool) -> Void
    @Binding var zoomedID: UUID?
    let askDelete: () -> Void

    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var localZoom = false

    var body: some View {
        ZStack {
            if record.kind == .video {
                if let player {
                    // The clip is fitted to its own shape, so a landscape one is wide and its controls offer full screen.
                    // Room is left for the header, and for the bottom bar or the redevelop panel. Held sideways, a wide clip
                    // takes the whole screen turned to match.
                    GeometryReader { geo in
                        let turned = turn != 0
                        let top: CGFloat = 52
                        let bottom: CGFloat = 72
                        let fitted = CGSize(width: geo.size.width, height: max(geo.size.height - top - bottom, 0))
                        VideoPlayer(player: player)
                            .frame(width: turned ? geo.size.height : fitted.width, height: turned ? geo.size.width : fitted.height)
                            .rotationEffect(.degrees(turn))
                            .position(x: geo.size.width / 2, y: turned ? geo.size.height / 2 : top + fitted.height / 2)
                            .animation(.smooth(duration: 0.35), value: turned)

                    }
                } else {
                    ProgressView().tint(.white)
                }
            } else if let image {
                ZoomableImage(image: image, isZoomed: $localZoom)
                    .onLongPressGesture(minimumDuration: 0.6) {
                        Haptics.impact(.medium)
                        askDelete()
                    }
                    .transition(.opacity)
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(record.id)-\(record.lookKey)") {
            if record.kind == .video {
                await loadVideo()
            } else {
                let url = model.url(.processed, for: record)
                let loaded = await Task.detached(priority: .userInitiated) {
                    ImageDecoding.image(at: url, maxPixels: ImageDecoding.viewerPixels)
                }.value
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { image = loaded }
            }
        }
        .onChange(of: editing) { _, editing in if editing { player?.pause() } }
        .onChange(of: isCurrent) { _, shown in
            if !shown {
                player?.pause()
                localZoom = false
            }
        }
        .onDisappear {
            player?.pause()
            localZoom = false
            if zoomedID == record.id { zoomedID = nil }
        }
        .onChange(of: localZoom) { _, value in
            if isCurrent && value { zoomedID = record.id }
            else if zoomedID == record.id { zoomedID = nil }
        }
    }

    private func loadVideo() async {
        let item = AVPlayerItem(url: model.videoURL(for: record))
        if let track = try? await item.asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let shown = size.applying(transform)
            reportShape(abs(shown.width) > abs(shown.height))
        }
        let player = self.player ?? AVPlayer()
        // Before the first item the player's time is invalid, and seeking to it raises an Objective-C exception
        // that Swift cannot catch.
        let now = player.currentTime()
        let resume = player.currentItem != nil && now.isValid && now.seconds.isFinite ? now : .zero
        let wasPlaying = player.timeControlStatus != .paused
        guard !Task.isCancelled else { return }
        player.replaceCurrentItem(with: item)
        if resume.seconds > 0 { await player.seek(to: resume) }
        if wasPlaying && !editing { player.play() }
        self.player = player
    }
}

/// A photo that pinches to zoom (up to 5×) and pans while zoomed. A double tap zooms to 2.5× or back to fit.
struct ZoomableImage: View {
    let image: UIImage
    @Binding var isZoomed: Bool

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @GestureState private var pinching = false
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .scaleEffect(scale)
            .offset(offset)
            .gesture(
                MagnifyGesture()
                    .updating($pinching) { _, active, _ in active = true }
                    .onChanged { value in
                        scale = min(max(lastScale * value.magnification, 1), 5)
                        // Known as soon as the pinch begins, so a larger preview can start to be made.
                        if scale > 1.05, !isZoomed { isZoomed = true }
                    }
                    .onEnded { _ in
                        // A pinch is a look: with the fingers off, the picture settles back where it was.
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { reset() }
                    }
            )
            .simultaneousGesture(
                DragGesture()
                    .onChanged { value in
                        guard scale > 1 else { return }
                        offset = CGSize(
                            width: lastOffset.width + value.translation.width,
                            height: lastOffset.height + value.translation.height
                        )
                    }
                    .onEnded { _ in lastOffset = offset },
                including: isZoomed ? .all : .subviews
            )
            .onChange(of: pinching) { _, active in
                if !active && scale != lastScale { reset() }
            }
            .onChange(of: isZoomed) { _, zoomed in
                if !zoomed && scale != 1 { reset() }
            }
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    withAnimation(.easeOut(duration: 0.2)) {
                        if scale > 1 {
                            reset()
                        } else {
                            scale = 2.5
                            lastScale = 2.5
                            isZoomed = true
                        }
                    }
                }
            )
    }

    private func reset() {
        scale = 1
        lastScale = 1
        offset = .zero
        lastOffset = .zero
        isZoomed = false
    }
}
