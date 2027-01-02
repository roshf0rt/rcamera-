import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

final class StateModel: ObservableObject {
    @Published var preview: UIImage?
    @Published var original: UIImage?
    @Published var grade = Grade()
    @Published var message: String?
    @Published var busy = false
    var redraw: ()->Void = {}
    var close: ()->Void = {}
    var save: ()->Void = {}
}

private struct Controls: View {
    @ObservedObject var model: StateModel
    @GestureState var compare = false
    var body: some View {
        VStack(spacing:12) {
            #if YCAction
            HStack {
                Button("Отмена",action:model.close)
                Spacer()
                Button("Сохранить копию",action:model.save).bold().disabled(model.preview == nil || model.busy)
            }.padding(.top,10)
            #endif
            if let message = model.message {
                Text(message).font(.footnote).foregroundStyle(.orange)
            }
            ZStack {
                Color.black
                if let picture = compare ? model.original : model.preview {
                    Image(uiImage:picture).resizable().scaledToFit()
                }
                if model.busy || (model.preview == nil && model.message == nil) {ProgressView().tint(.white)}
            }
            .clipShape(RoundedRectangle(cornerRadius:12))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).updating($compare) { _,state,_ in state = true })
            .accessibilityLabel("Удерживайте для сравнения с оригиналом")
            HStack {
                Text(compare ? "Оригинал" : "yCam").font(.headline)
                Spacer()
                Button("Сбросить") {model.grade = Grade(); model.redraw()}
            }
            HStack {
                ForEach([-1,0,1],id:\.self) { value in
                    Button {
                        model.grade.crossover = Double(value)
                        model.redraw()
                    } label:{
                        Text(["Reverse","Balance","Normal"][value+1]).font(.subheadline.bold())
                            .frame(maxWidth:.infinity,minHeight:38)
                            .foregroundStyle(model.grade.crossover == Double(value) ? Color.black : Color.white)
                            .background(model.grade.crossover == Double(value) ? Color.orange : Color(white:0.16),in:Capsule())
                    }
                }
            }
            row("Crossover",$model.grade.crossover,-1...1)
            row("Сила",$model.grade.strength,0...1)
            row("EV",$model.grade.exposure,-2...2)
            row("Контраст",$model.grade.contrast,0.5...1.5)
        }
        .padding(.horizontal,16).padding(.bottom,10).background(Color.black)
        .tint(.orange).preferredColorScheme(.dark)
    }
    private func row(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width:84,alignment:.leading)
            Slider(value:Binding(get:{value.wrappedValue},set:{value.wrappedValue = $0;model.redraw()}),in:range,step:0.01)
            Text(String(format:"%.2f",value.wrappedValue)).monospacedDigit().frame(width:47,alignment:.trailing)
        }.font(.subheadline)
    }
}

final class FilterController: UIViewController {
    private let model = StateModel()
    private let queue = DispatchQueue(label:"local.grade",qos:.userInitiated)
    private let pipeline = Pipeline()
    private var source: URL?
    private var thumb: CGImage?
    private var pending: DispatchWorkItem?
    private var generation = 0
    #if YCPhotos
    private var input: PHContentEditingInput?
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        model.redraw = { [weak self] in self?.refresh() }
        let host = UIHostingController(rootView:Controls(model:model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth,.flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent:self)
        #if YCAction
        model.close = {[weak self] in self?.close()}
        model.save = {[weak self] in self?.save()}
        loadAttachment()
        #endif
    }

    private func open(_ url: URL, orientation: Int32? = nil) {
        source = url
        queue.async {
            let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceCreateThumbnailWithTransform:orientation == nil, kCGImageSourceThumbnailMaxPixelSize:1280]
            guard let src = CGImageSourceCreateWithURL(url as CFURL,nil),
                  var cg = CGImageSourceCreateThumbnailAtIndex(src,0,options as CFDictionary) else {
                DispatchQueue.main.async {self.model.message = Issue.image.localizedDescription}
                return
            }
            if let orientation, (2...8).contains(orientation) {
                let ci = CIImage(cgImage:cg).oriented(forExifOrientation:orientation)
                if let adjusted = CIContext().createCGImage(ci,from:ci.extent) {cg = adjusted}
            }
            let image = cg
            DispatchQueue.main.async {
                self.thumb = image
                self.model.original = UIImage(cgImage:image)
                self.refresh()
            }
        }
    }

    private func refresh() {
        guard let thumb else {return}
        pending?.cancel()
        generation += 1
        let token = generation, grade = model.grade
        let job = DispatchWorkItem { [weak self] in
            guard let self else {return}
            let result = Result {try self.pipeline.preview(grade,source:thumb)}
            DispatchQueue.main.async {
                guard token == self.generation else {return}
                do {self.model.preview = try result.get();self.model.message = nil}
                catch {self.model.message = error.localizedDescription}
            }
        }
        pending = job
        queue.asyncAfter(deadline:.now()+0.016,execute:job)
    }

    #if YCAction
    private func loadAttachment() {
        let type = UTType.image.identifier
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        guard let provider = items.flatMap({$0.attachments ?? []}).first(where:{$0.hasItemConformingToTypeIdentifier(type)}) else {
            model.message = Issue.image.localizedDescription
            return
        }
        provider.loadFileRepresentation(forTypeIdentifier:type) { url,_ in
            do {
                guard let url else {throw Issue.image}
                let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
                try FileManager.default.copyItem(at:url,to:target)
                DispatchQueue.main.async {self.open(target)}
            } catch {
                DispatchQueue.main.async {self.model.message = error.localizedDescription}
            }
        }
    }

    private func close() {
        pending?.cancel()
        if let source {try? FileManager.default.removeItem(at:source)}
        extensionContext?.completeRequest(returningItems:nil)
    }
    private func save() {
        guard let source, !model.busy else {return}
        model.busy = true
        let grade = model.grade
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".jpg")
        queue.async {
            do {
                defer {try? FileManager.default.removeItem(at:destination)}
                try self.pipeline.export(grade,source:source,orientation:nil,to:destination)
                try PHPhotoLibrary.shared().performChangesAndWait {
                    PHAssetCreationRequest.forAsset().addResource(with:.photo,fileURL:destination,options:nil)
                }
                DispatchQueue.main.async {self.close()}
            } catch {
                DispatchQueue.main.async {self.model.busy = false; self.model.message = error.localizedDescription}
            }
        }
    }
    #endif
}

#if YCPhotos
extension FilterController: PHContentEditingController {
    func canHandle(_ adjustmentData: PHAdjustmentData) -> Bool {
        adjustmentData.formatIdentifier == "com.roshf0rt.godoxycam.grade" &&
        adjustmentData.formatVersion == "1" &&
        (try? JSONDecoder().decode(Grade.self,from:adjustmentData.data)) != nil
    }
    func startContentEditing(with contentEditingInput: PHContentEditingInput, placeholderImage: UIImage) {
        input = contentEditingInput
        if let data = contentEditingInput.adjustmentData, canHandle(data),
           let grade = try? JSONDecoder().decode(Grade.self,from:data.data) {model.grade = grade}
        guard let url = contentEditingInput.fullSizeImageURL else {model.message = Issue.image.localizedDescription;return}
        open(url,orientation:contentEditingInput.fullSizeImageOrientation)
    }
    func finishContentEditing(completionHandler: @escaping (PHContentEditingOutput?) -> Void) {
        guard let input, let source else {completionHandler(nil); return}
        let grade = model.grade
        pending?.cancel()
        queue.async {
            do {
                let output = PHContentEditingOutput(contentEditingInput:input)
                try self.pipeline.export(grade,source:source,orientation:input.fullSizeImageOrientation,to:output.renderedContentURL)
                output.adjustmentData = PHAdjustmentData(formatIdentifier:"com.roshf0rt.godoxycam.grade",formatVersion:"1",
                                                         data:try JSONEncoder().encode(grade))
                DispatchQueue.main.async {completionHandler(output)}
            } catch {
                DispatchQueue.main.async {self.model.message = error.localizedDescription;completionHandler(nil)}
            }
        }
    }
    var shouldShowCancelConfirmation: Bool {false}
    func cancelContentEditing() {pending?.cancel()}
}
#endif
