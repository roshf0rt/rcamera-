import SwiftUI

private extension View {
    func roundControl(_ color: Color = Color.white.opacity(0.1)) -> some View {
        self.font(.system(size:16,weight:.semibold)).frame(width:44,height:44).background(color,in:Circle())
    }
    func notice(_ message: Binding<String?>) -> some View {
        self.alert("yC Studio",isPresented:Binding(get:{message.wrappedValue != nil},set:{if !$0 {message.wrappedValue = nil}})) {
            Button("OK") {message.wrappedValue = nil}
        } message: {Text(message.wrappedValue ?? "")}
    }
}


private enum Tab: String, CaseIterable {
    case light = "Свет", color = "Цвет", film = "Плёнка", crop = "Кадр", print = "Стиль"
    var icon: String {
        switch self {
        case .light: return "sun.max"
        case .color: return "paintpalette"
        case .film: return "circle.hexagongrid"
        case .crop: return "crop"
        case .print: return "camera.filters"
        }
    }
}
private struct Request: Equatable {
    let edit: Edit
    let before: Bool
}
struct Editor: View {
    let item: RollItem
    let close: () -> Void
    @State private var edit: Edit
    @State private var previous: [Edit] = []
    @State private var next: [Edit] = []
    @State private var baseline: Edit?
    @State private var tab: Tab? = .print
    @State private var image: UIImage?
    @State private var message: String?
    @State private var saving = false
    @GestureState private var before = false
    @AppStorage("YCStudio.clipboard") private var clip = Data()
    @AppStorage("YCStudio.preset") private var preset = Data()

    init(item: RollItem, close: @escaping () -> Void) {
        self.close = close
        self.item = item
        let saved = UserDefaults.standard.data(forKey:"YCStudio.preset").flatMap {try? JSONDecoder().decode(Edit.self,from:$0)}
        _edit = State(initialValue:Edit.read(item.sidecar) ?? saved ?? Edit())
    }
    var body: some View {
        VStack(spacing:0) {
            header
            ZStack {
                Color.black
                if let image {Image(uiImage:image).resizable().scaledToFit()} else {ProgressView()}
                if saving {ProgressView("Экспорт…").padding(20).background(.ultraThinMaterial,in:RoundedRectangle(cornerRadius:18))}
            }.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance:0).updating($before) {_,v,_ in v = true})
                .overlay(alignment:.topTrailing) {
                    Text(before ? "Оригинал" : "\(item.isRAW ? "RAW" : "SDR")  ·  yCam")
                        .font(.caption.monospaced()).padding(8).background(.black.opacity(0.52),in:Capsule()).padding(10).allowsHitTesting(false)
                }
                .task(id:Request(edit:edit,before:before)) {
                    do {
                        try await Task.sleep(nanoseconds:18_000_000)
                        let frame = try await Studio.shared.frame(item.url,edit:edit,before:before)
                        try Task.checkCancellation()
                        image = frame
                    } catch is CancellationError {} catch {message = error.localizedDescription}
                }
            if let tab {
                ScrollView {
                    adjustments(tab).padding(.horizontal,18).padding(.vertical,14)
                }.frame(height:221)
            }
            HStack(spacing:0) {
                ForEach(Tab.allCases,id:\.self) {t in
                    Button {tab = tab == t ? nil : t} label:{
                        VStack(spacing:5) {
                            Image(systemName:t.icon).font(.system(size:20)).frame(height:26)
                            Text(t.rawValue).font(.caption.weight(.medium))
                        }.foregroundStyle(tab == t ? Color.orange : .secondary).frame(maxWidth:.infinity,minHeight:62).contentShape(Rectangle())
                    }
                }
            }.padding(.bottom,5)
        }.background(Color(white:0.065).ignoresSafeArea()).foregroundStyle(.white)
            .disabled(saving).interactiveDismissDisabled()
            .onChange(of:edit) {if baseline == nil {persist()}}
            .notice($message)
    }
    private var header: some View {
        HStack(spacing:8) {
            Button {if persist() { close() }} label:{Image(systemName:"chevron.left").roundControl()}.accessibilityLabel("Закрыть")
            Button {if let v = previous.popLast() {next.append(edit); edit = v}} label:{Image(systemName:"arrow.uturn.backward").roundControl()}.disabled(previous.isEmpty)
            Button {if let v = next.popLast() {previous.append(edit); edit = v}} label:{Image(systemName:"arrow.uturn.forward").roundControl()}.disabled(next.isEmpty)
            Spacer()
            Menu {
                ShareLink(item:item.url) {Label("Оригинал",systemImage:"square.and.arrow.up")}
                Button("Скопировать цвет") { clip = colorData }
                Button("Вставить цвет") {paste(clip)}.disabled(clip.isEmpty)
                Button("Стиль по умолчанию") {preset = colorData; message = "Цвет сохранён для новых кадров."}
                Button("Убрать стиль по умолчанию") {preset = Data()}.disabled(preset.isEmpty)
                Button("Сбросить правки",role:.destructive) {change {$0 = Edit()}}
            } label:{Image(systemName:"ellipsis").roundControl()}
            Button {export()} label:{Image(systemName:"square.and.arrow.down").roundControl(.orange).foregroundStyle(.black)}
                .disabled(image == nil).accessibilityLabel("Сохранить в Фото")
        }.padding(.horizontal,12).padding(.vertical,8)
    }
    @ViewBuilder private func adjustments(_ t: Tab) -> some View {
        switch t {
        case .light:
            row("Экспозиция · EV",\.ev,-3...3)
            row("Тени",\.shadows)
            row("Света",\.lights)
            row("S-контраст",\.contrast)
            row("Точка перегиба",\.pivot,0.12...0.88)
        case .color:
            row("Температура",\.warmth)
            row("Оттенок",\.tint)
            row("Насыщенность",\.saturation)
        case .film:
            row("Зерно",\.grain,0...1)
            row("Размер зерна",\.size,0.5...4)
            row("Ореол · Halation",\.halo,0...1)
        case .crop:
            HStack {
                Picker("Пропорции",selection:Binding(get:{edit.ratio},set:{v in change {$0.ratio = v}})) {
                    ForEach(Edit.aspects.indices,id:\.self) {i in Text(Edit.aspects[i]).tag(i)}
                }
                Spacer()
                Button {change {$0.rotation = ($0.rotation+1)%4}} label:{Image(systemName:"rotate.right").roundControl()}
            }
            row("Масштаб",\.zoom,1...3)
            row("По горизонтали",\.x)
            row("По вертикали",\.y)
        case .print:
            HStack(spacing:10) {
                ForEach([-1,0,1],id:\.self) {i in
                    Button {change {$0.crossover = Double(i)}} label:{
                        ZStack(alignment:.bottomLeading) {
                            Color(white:0.16)
                            Mini(item:item,edit:edit,amount:Double(i))
                            LinearGradient(colors:[.clear,.black.opacity(0.78)],startPoint:.center,endPoint:.bottom)
                            Text(["Reverse","Balance","Normal"][i+1]).font(.caption.bold()).padding(8)
                        }.frame(height:70).clipShape(RoundedRectangle(cornerRadius:14))
                            .overlay {RoundedRectangle(cornerRadius:14).stroke(edit.crossover == Double(i) ? Color.orange : .clear,lineWidth:2)}
                    }
                }
            }.padding(.bottom,8)
            row("Crossover",\.crossover)
            row("Сила LUT",\.strength,0...1)
        }
    }
    private func row(_ title: String, _ key: WritableKeyPath<Edit,Double>, _ range: ClosedRange<Double> = -1...1) -> some View {
        VStack(spacing:0) {
            HStack {
                Text(title)
                Spacer()
                Button {change {$0[keyPath:key] = Edit()[keyPath:key]}} label:{
                    Text(String(format:"%.2f",edit[keyPath:key])).monospacedDigit().foregroundStyle(.orange)
                }
            }.font(.subheadline.weight(.medium))
            Slider(value:$edit[dynamicMember:key],in:range,step:0.01) {active in
                if active {baseline = edit}
                else {
                    if let b = baseline, b != edit {record(b)}
                    baseline = nil; persist()
                }
            }
        }.frame(minHeight:57)
    }
    @discardableResult private func persist() -> Bool {
        do {try edit.save(item.sidecar); return true} catch {message = error.localizedDescription; return false}
    }
    private func record(_ e: Edit) {previous = Array((previous+[e]).suffix(60)); next = []}
    private func change(_ update: (inout Edit)->Void) {
        var v = edit; update(&v)
        if v != edit {record(edit); edit = v}
    }
    private var colorData: Data {
        var v = edit; v.ratio = 0; v.rotation = 0; v.x = 0; v.y = 0; v.zoom = 1
        return (try? JSONEncoder().encode(v)) ?? Data()
    }
    private func paste(_ data: Data) {
        guard var v = try? JSONDecoder().decode(Edit.self,from:data) else {return}
        v.ratio = edit.ratio; v.rotation = edit.rotation; v.x = edit.x; v.y = edit.y; v.zoom = edit.zoom
        change {$0 = v}
    }
    private func export() {
        saving = true
        Task {
            defer {saving = false}
            do {try await Studio.shared.export(item.url,edit:edit); message = "JPEG сохранён в «Фото»."}
            catch {message = error.localizedDescription}
        }
    }
}
private struct Mini: View {
    let item: RollItem
    var edit: Edit
    let amount: Double
    @State private var frame: UIImage?
    var body: some View {
        Color.clear.overlay {
            if let frame {Image(uiImage:frame).resizable().scaledToFill()}
        }.clipped().task(id:edit) {
            do {try await Task.sleep(nanoseconds:220_000_000)} catch {return}
            var v = edit; v.crossover = amount; v.strength = 1
            frame = try? await Studio.shared.frame(item.url,edit:v,before:false)
        }
    }
}
