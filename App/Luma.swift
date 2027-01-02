import LumaCore
import PhotosUI
import UniformTypeIdentifiers
import ImageIO
import SwiftUI
@main struct LumaApp: App {
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark).tint(.orange) }
    }
}

extension View {
    func roundControl(_ color: Color = Color.white.opacity(0.1)) -> some View {
        self.font(.system(size:17,weight:.semibold)).frame(width:46,height:46).background(color,in:Circle())
    }
    func notice(_ message: Binding<String?>) -> some View {
        self.alert("Luma A2",isPresented:Binding(get:{message.wrappedValue != nil},set:{if !$0 {message.wrappedValue = nil}})) {
            Button("OK") {message.wrappedValue = nil}
        } message: {Text(message.wrappedValue ?? "")}
    }
}
enum Panel: Int, Identifiable {
    case light, roll, fromGodox
    var id:Int {rawValue}
}
struct ContentView: View {
    @StateObject private var camera = Camera()
    @StateObject private var flash = Flash()
    @Environment(\.scenePhase) private var lifecycle
    @State private var panel: Panel?
    @State private var returningFromGodox = false
    @State private var editing: RollItem?
    @State private var ambientManual = false
    @State private var ambientISO = 100.0
    @State private var ambientSpeed = 250
    @State private var armed = false
    @State private var waitingForLight = false
    @State private var remote = false
    @State private var remoteKey = RemoteButton()
    @State private var ev = 0.0
    @AppStorage("iso") private var flashISO = 100.0
    @AppStorage("speed") private var flashSpeed = 30
    @AppStorage("offset") private var offset = 0
    @AppStorage("power") private var power = 7
    @AppStorage("raw") private var raw = true
    @State private var adjustISO = false
    @State private var adjustedAt = 0.0
    @State private var message: String?
    private var exposure: Exposure {
        Exposure(armed:armed,ambientManual:ambientManual,ambientSpeed:ambientSpeed,ambientISO:ambientISO,flashSpeed:flashSpeed,flashISO:flashISO)
    }
    private var manual: Bool {exposure.manual}
    private var speed: Int {exposure.speed}
    private var iso: Double {exposure.iso}
    private var sensitivity: Binding<Double> {armed ? $flashISO : $ambientISO}
    private var available: [Int] {armed ? camera.speeds.filter {Exposure.sync.contains($0)} : camera.speeds}
    private func switchMode() {
        if !ambientManual, let v = camera.meteredManual() {
            ambientSpeed = v.0; ambientISO = v.1
        }
        ambientManual.toggle()
    }
    private var screen: some View {
        VStack(spacing:12) {
            header.disabled(camera.listening)
            ZStack {
                Finder(camera:camera,manual:manual).allowsHitTesting(!camera.listening)
                if !camera.ready && !camera.busy && !adjustISO {ProgressView().allowsHitTesting(false)}
                VStack {
                    HStack {
                        Text(manual ? "M  ·  1/\(speed)   ISO \(Int(iso))" : String(format:"AE   %+.1f EV",ev))
                        Spacer()
                        if camera.listening {Text("TEST  ·  JPEG").foregroundStyle(.orange)}
                        else if remote {Text("A2  ·  LED").foregroundStyle(.orange)}
                        else if armed {Text("A2  ·  1/\(1 << power)").foregroundStyle(flash.ready ? Color.orange : .white)}
                    }
                    .font(.system(.caption,design:.monospaced,weight:.semibold))
                    .shadow(radius:2).padding(14).background(LinearGradient(colors:[.black.opacity(0.42),.clear],startPoint:.top,endPoint:.bottom))
                    Spacer()
                    if camera.clipping && manual {
                        Label(armed ? "Пересвет · уменьшите ISO или выдержку" : "Пересвет · нажмите M для перехода в AE",systemImage:"exclamationmark.triangle.fill")
                            .font(.caption.bold()).foregroundStyle(.orange).padding(10)
                            .background(.black.opacity(0.78),in:Capsule()).padding(.bottom,12)
                    }
                }.allowsHitTesting(false)
            }
            .aspectRatio(0.75,contentMode:.fit).clipShape(RoundedRectangle(cornerRadius:20))
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            if camera.listening {
                OpticalProgress(seconds:camera.pulseCountdown,cancel:camera.cancelPulse)
            } else {
                controls
                bottom
            }
        }
        .padding(.horizontal,10).padding(.bottom,8).background(Color(white:0.035).ignoresSafeArea())
        .foregroundStyle(.white)
    }
    private var acceptsRemote: Bool {
        remote && !armed && panel == nil && editing == nil && lifecycle == .active &&
        !returningFromGodox && message == nil && camera.ready && !camera.busy &&
        !adjustISO && !flash.busy
    }
    private func receiveRemote(_ phase: RemoteButton.Phase) {
        guard remoteKey.receive(phase,now:host(),enabled:acceptsRemote) else {return}
        flash.log("iOS capture input · TEST mode · RAW \(raw && camera.canRaw)")
        camera.shoot(flash:nil,stops:power,offset:0,speed:speed,raw:camera.canRaw && raw,remote:true)
    }
    private func toggleRemote() {
        guard !camera.busy, !flash.busy else {return}
        flash.close(reset:true)
        armed = false
        remote.toggle()
        remoteKey = RemoteButton()
        flash.log(remote ? "TEST on · system capture input · no BLE writes" : "TEST off")
        panel = nil
    }
    private func preparePulse() {
        guard !camera.busy, !flash.busy else {return}
        flash.close(reset:true)
        armed = false
        remote = false
        waitingForLight = true
        panel = nil
    }
    private func didDismissPanel() {
        guard waitingForLight else {return}
        waitingForLight = false
        guard lifecycle == .active, editing == nil else {return}
        camera.listenForPulse(trace:flash.log)
    }
    private var monitored: some View {
        screen.remoteCapture(enabled:acceptsRemote,handle:receiveRemote)
        .onAppear {resume()}
        .onChange(of:acceptsRemote) { _,enabled in
            if !enabled {remoteKey = RemoteButton()}
        }
        .onChange(of:lifecycle) { _,phase in
            if phase == .active {
                if returningFromGodox {
                    returningFromGodox = false
                    panel = .fromGodox
                }
                resume()
                if armed && flash.selected == nil && !flash.scanning && flash.results.isEmpty && editing == nil {
                    flash.scan(automatic:true)
                }
            }
            if phase != .active {camera.cancelPulse(); waitingForLight = false}
            if phase == .background {flash.close(reset:true); camera.stop()}
        }
        .onChange(of:exposure) {configure()}
        .onChange(of:ev) {configure()}
        .onChange(of:camera.rangeISO) {
            let bounds = camera.rangeISO
            flashISO = min(max(bounds.lowerBound,flashISO),bounds.upperBound)
            ambientISO = min(max(bounds.lowerBound,ambientISO),bounds.upperBound)
        }
        .onChange(of:camera.image) { _,item in if let item {open(item); camera.image = nil} }
        .onChange(of:camera.errorText) { _,e in if let e {message = e; camera.errorText = nil} }
        .onChange(of:flash.errorText) { _,e in if panel == nil, let e {message = e; flash.errorText = nil} }
    }
    var body: some View {
        monitored.sheet(item:$panel,onDismiss:didDismissPanel) { item in
            switch item {
            case .light:
                FlashPanel(flash:flash,armed:$armed,power:$power,offset:$offset,remote:remote,preparePulse:preparePulse,toggleRemote:toggleRemote,openGodox:openGodox)

            case .roll, .fromGodox:
                Roll(pickFromPhotos:item == .fromGodox) { item in
                    panel = nil
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.35) {open(item)}
                }
            }
        }
        .fullScreenCover(item:$editing,onDismiss:{resume()}) {item in Editor(item:item)}
        .notice($message)
    }
    private func openGodox() {
        guard !flash.busy else {return}
        let url = URL(string:"godoxcamera://")!
        flash.close(reset:true)
        armed = false
        panel = nil
        remote = false
        returningFromGodox = true
        camera.stop()
        DispatchQueue.main.asyncAfter(deadline:.now()+0.4) {
            UIApplication.shared.open(url) {ok in
                if !ok {
                    returningFromGodox = false
                    resume()
                    message = "Не удалось открыть Godox Camera. Установите приложение или импортируйте снимок через плёнку."
                }
            }
        }
    }
    private func open(_ item: RollItem) {camera.stop(); editing = item}
    private func resume() {
        guard editing == nil else {return}
        camera.start(manual:manual,iso:iso,speed:speed,ev:ev)
    }
    private func configure() {
        let now = host()
        guard !adjustISO || now-adjustedAt >= 0.05 else {return}
        adjustedAt = now
        camera.configure(manual,iso,speed,ev)
    }
    private func sliding(_ active: Bool) {
        adjustISO = active
        if !active {camera.configure(manual,iso,speed,ev)}
    }
    private var header: some View {
        HStack {
            Button {panel = .light} label:{
                HStack(spacing:6) {
                    Image(systemName:remote ? "camera.aperture" : armed ? "bolt.fill" : "bolt.slash.fill")
                    Text("A2").bold()
                    Circle().fill(remote ? Color.orange : flash.ready ? .green : .gray).frame(width:7,height:7)
                }.foregroundStyle(armed || remote ? Color.orange : .white).padding(.horizontal,15).frame(height:44).background(.white.opacity(0.10),in:Capsule())
            }
            Spacer()
            Text("LUMA").font(.system(size:16,weight:.heavy)).tracking(4)
            Spacer()
            Button(!camera.listening && raw && camera.canRaw ? "RAW" : "JPEG") { raw.toggle() }
                .font(.system(.subheadline,design:.monospaced,weight:.bold))
                .frame(width:84,height:44).background(.white.opacity(0.1),in:Capsule()).disabled(!camera.canRaw)
        }.disabled(camera.busy)
    }
    private func linkAction() {
        if flash.powerOnly {panel = .light; return}
        if flash.devices.failed != nil {panel = .light; return}
        if let one = flash.single {
            flash.connect(one)
        } else {
            panel = .light
            if flash.selected == nil && !flash.scanning && flash.results.isEmpty {flash.scan(automatic:true)}
        }
    }
    private var linkTitle: String {
        if flash.powerOnly {return "A2 · синхронизация недоступна"}
        if flash.devices.failed != nil {return "Ошибка A2 · подробнее"}
        if let one = flash.single {return "Подключить " + one.info.name}
        if flash.needsSelection && !flash.scanning {return "Выбрать вспышку A2"}
        return flash.status
    }
    private var controls: some View {
        VStack(spacing:6) {
            if remote {
                Button {panel = .light} label:{
                    Label("Нажмите TEST на вспышке A2",systemImage:"camera.aperture")
                        .font(.subheadline.bold()).foregroundStyle(.orange)
                        .padding(.horizontal,14).frame(minHeight:40)
                        .background(.white.opacity(0.08),in:Capsule())
                }
            } else if armed {
                Button(action:linkAction) {
                    HStack(spacing:6) {
                        Image(systemName:flash.ready ? "checkmark.circle.fill" : "bolt.horizontal.circle")
                        Text(linkTitle).lineLimit(1).minimumScaleFactor(0.75)
                        if !flash.ready {Image(systemName:"chevron.right")}
                    }
                    .font(.subheadline.bold()).foregroundStyle(flash.ready ? Color.green : .orange)
                    .padding(.horizontal,14).frame(minHeight:40)
                    .background(.white.opacity(0.08),in:Capsule())
                }
            }
            HStack(spacing:14) {
                Button(manual ? "M" : "AE") {switchMode()}.roundControl().disabled(armed || adjustISO)
                if manual {
                    Menu {
                        ForEach(available,id:\.self) { s in
                            Button("1/\(s)") {
                                if armed {flashSpeed = s} else {ambientSpeed = s}
                            }
                        }
                    } label: {Text("1/\(speed)").frame(minWidth:48,minHeight:44)}
                    Text("ISO")
                    Slider(value:sensitivity,in:camera.rangeISO,step:1) {v in sliding(v)}
                } else {
                    Image(systemName:"plusminus.circle")
                    Slider(value:$ev,in:-2...2,step:0.1) {v in sliding(v)}
                    Button("0.0") {ev = 0}.frame(width:44,height:44)
                }
            }.font(.system(.subheadline,design:.monospaced,weight:.bold))
        }.padding(.horizontal,10).disabled(camera.busy || flash.busy)
    }
    private var bottom: some View {
        HStack {
            Button {panel = .roll} label: {Image(systemName:"photo.stack").roundControl()}.accessibilityLabel("Плёнка")
            Spacer()
            if armed && flash.powerOnly {
                Button(action:openGodox) {
                    VStack(spacing:4) {
                        Image(systemName:"arrow.up.forward.app.fill").font(.title2)
                        Text("Godox").font(.caption.bold())
                    }.foregroundStyle(.black).frame(width:78,height:78).background(.orange,in:Circle())
                }.accessibilityLabel("Снять в Godox Camera")
            } else if armed && flash.selected == nil && !camera.busy {
                Button(action:linkAction) {
                    Image(systemName:"bolt.horizontal.circle.fill")
                        .font(.system(size:57)).foregroundStyle(.orange)
                        .frame(width:78,height:78)
                }.accessibilityLabel("Подключить вспышку")
            } else {
            Button {
                camera.shoot(flash:armed ? flash : nil,stops:power,offset:offset,speed:speed,raw:camera.canRaw && raw)
            } label:{
                ZStack {
                    Circle().strokeBorder(.white,lineWidth:3)
                    Circle().fill(armed ? Color.orange : .white).padding(7)
                    if camera.busy {ProgressView().tint(.black)}
                }.frame(width:78,height:78)
            }
            .disabled(!camera.ready || camera.busy || adjustISO || (armed && (!manual || !flash.ready)))
            .opacity(camera.ready && (!armed || flash.ready) ? 1 : 0.45).accessibilityLabel(remote ? "Снять без вспышки A2" : "Снять")
            }
            Spacer()
            Button {panel = .light} label:{Image(systemName:"slider.horizontal.3").roundControl()}.accessibilityLabel("Настройки A2")
        }.padding(.horizontal,20).disabled(camera.busy || flash.busy)
    }
}
private struct A2Picker: View {
    @ObservedObject var flash: Flash
    @Binding var armed: Bool
    @State private var showAll = false
    @State private var pending: Flash.Nearby?

    var body: some View {
        let named = flash.results.filter {$0.info.match == .named}
        let candidates = named.isEmpty ? flash.results.filter {$0.info.match == .possible} : named
        let others = flash.results.filter {named.isEmpty ? $0.info.match == .other : $0.info.match != .named}
        Section {
            ForEach(candidates) {device in row(device)}
            if !others.isEmpty {
                DisclosureGroup("Другие устройства BLE (\(others.count))",isExpanded:$showAll) {
                    Text("Выбирайте только свою A2. Без имени её можно найти по уровню сигнала, поднеся вспышку ближе.").font(.footnote).foregroundStyle(.secondary)
                    ForEach(others) { device in row(device) }
                }
            }
            if flash.scanning {
                Button {flash.stopScan()} label: {
                    HStack {ProgressView().padding(.trailing,4); Text("Остановить поиск")}
                }.buttonStyle(.borderless)
            } else if flash.selected == nil {
                Button(flash.results.isEmpty ? "Найти Godox A2" : "Повторить поиск") {
                    flash.scan(automatic:armed)
                }.buttonStyle(.borderless)
            } else {
                Button((flash.synchronizedOnce || flash.powerOnly) ? "Отключить вспышку" : "Отменить подключение",role:.destructive) {
                    flash.close()
                    armed = false
                }.buttonStyle(.borderless).disabled(flash.busy)
            }
        } header: { Text("Устройства") }
        .confirmationDialog("Это ваша Godox A2?",isPresented:Binding(get:{pending != nil},set:{if !$0 {pending = nil}}),titleVisibility:.visible,presenting:pending) { device in
            Button("Проверить профиль A2") {flash.connect(device); armed = true}
            Button("Отмена",role:.cancel) {}
        } message: { device in
            Text("\(device.title). Устройство не распознано по имени. Проверьте, что это ваша вспышка. Тестовый импульс автоматически не запускается.")
        }
    }

    private func row(_ device: Flash.Nearby) -> some View {
        let active = flash.selected == device.id
        let failed = flash.devices.failed == device.id
        let closing = flash.cancelling.contains(device.id)
        return HStack(spacing:10) {
            VStack(alignment:.leading,spacing:4) {
                Text(device.title).fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.75)
                if active {
                    Text(flash.status).font(.footnote).foregroundStyle(flash.ready ? Color.green : .orange)
                } else if failed, let message = flash.devices.failure {
                    Text(message).font(.footnote).foregroundStyle(.red).fixedSize(horizontal:false,vertical:true)
                } else if !device.detail.isEmpty {
                    Text(device.detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength:0)
            if active {
                if flash.ready {
                    Image(systemName:"checkmark.circle.fill").foregroundStyle(.green).font(.title2)
                } else if flash.powerOnly {
                    Image(systemName:"link.circle.fill").foregroundStyle(.orange).font(.title2)
                } else if flash.synchronizedOnce {
                    Image(systemName:"clock").foregroundStyle(.orange)
                } else {
                    ProgressView().tint(.orange)
                }
            } else if closing {
                Text("Отключение…").font(.caption).foregroundStyle(.secondary)
            } else {
                Button(failed ? "Повторить" : device.info.match == .named ? "Подключить" : "Проверить") {
                    if device.info.match == .named {flash.connect(device); armed = true}
                    else {flash.stopScan(); pending = device}
                }
                .font(.subheadline.weight(.semibold)).buttonStyle(.bordered)
                .disabled(flash.selected != nil || flash.busy)
            }
        }.frame(minHeight:46)
    }
}

struct FlashPanel: View {
    @ObservedObject var flash: Flash
    @Binding var armed: Bool
    @Binding var power: Int
    @Binding var offset: Int
    let remote: Bool
    let preparePulse: () -> Void
    let toggleRemote: () -> Void
    let openGodox: () -> Void
    @Environment(\.dismiss) var dismiss
    @State private var alert: String?
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(action:preparePulse) {
                        Label("Поймать импульс · JPEG",systemImage:"bolt.viewfinder")
                    }.disabled(flash.busy)
                } footer: {
                    Text("Дождитесь отсчёта и нажмите TEST на A2. Держите телефон неподвижно. Камера сохранит один кадр видеопотока при резком увеличении яркости. Подключение к Luma по Bluetooth не требуется.")
                }
                if #available(iOS 18.0, *) {
                    RemoteControls(enabled:remote,change:toggleRemote).disabled(flash.busy)
                }
                if !remote {
                Section {
                    Toggle("Прямое управление A2",isOn:Binding(
                        get:{armed},
                        set:{ on in
                            armed = on
                            if on && flash.selected == nil {flash.scan(automatic:true)}
                            if !on {flash.stopScan()}
                        }
                    )).disabled(flash.busy)
                    Label(flash.status,systemImage:"dot.radiowaves.left.and.right")
                        .foregroundStyle(flash.ready ? Color.green : flash.devices.failed != nil ? .red : .secondary)
                } header: { Text("Bluetooth  ·  экспериментально") }
                A2Picker(flash:flash,armed:$armed)
                Section {
                    Picker("Мощность",selection:$power) {
                        ForEach((0...7).reversed(),id:\.self) { Text("1/\(1 << $0)").tag($0) }
                    }
                    if flash.powerOnly {
                        Button("Применить мощность 1/\(1 << power) на A2") {flash.applyPower(power)}
                        if flash.confirmedPower == power {
                            Label("A2 подтвердила настройку",systemImage:"checkmark.circle")
                        }
                    } else {
                        Stepper("Сдвиг  \(offset > 0 ? "+" : "")\(offset) мс",value:$offset,in:-18...32)
                        Button("Сбросить сдвиг") {offset = 0}
                        Button("Тестовый импульс  ·  1/\(1 << power)") {flash.fire(power)}.disabled(!flash.ready)
                    }
                } header: {Text("Ручной импульс")} footer:{
                    if flash.powerOnly {
                        Text("Доступен канал управления FEC0. Синхронизация в Luma недоступна. Настройка мощности экспериментальная и не запускает импульс.")
                    } else {
                        Text("Начните с 1/30 с и 1/128. Плюс сдвигает импульс позже. Перед спуском проверьте готовность самой вспышки.")
                    }
                }.disabled(flash.busy)
                }
                Section {
                    Button(action:openGodox) {
                        Label("Ксенон и TTL в Godox Camera",systemImage:"arrow.up.forward.app")
                    }.disabled(flash.busy)
                    ShareLink(item:flash.history.joined(separator:"\n")) {Label("Поделиться журналом A2",systemImage:"square.and.arrow.up")}.disabled(flash.history.isEmpty)
                } footer: {Text("Для синхронизации или TTL сохраните кадр в «Фото» через Godox Camera. Вернитесь в Luma и выберите снимок для обработки.")}
            }.navigationTitle("Godox A2").navigationBarTitleDisplayMode(.inline)
                .toolbar {Button("Готово") {dismiss()}}
                .onDisappear {if !armed {flash.stopScan()}}
                .onChange(of:flash.errorText) {_,v in if let v {alert = v; flash.errorText = nil}}
                .notice($alert)
        }
    }
}

struct Roll: View {
    let pickFromPhotos: Bool
    let pick: (RollItem)->Void
    @Environment(\.dismiss) var dismiss
    @State private var items = [RollItem]()
    @State private var selection: PhotosPickerItem?
    @State private var presentImport = false
    @State private var openedPicker = false
    @State private var files = false
    @State private var working = false
    @State private var message: String?
    @State private var deleting: RollItem?
    private var gallery: some View {
            ScrollView {
                HStack {
                    Button {presentImport = true} label:{Label("Фото",systemImage:"photo")}
                    Button {files = true} label:{Label("Файлы",systemImage:"folder")}
                }.buttonStyle(.bordered).controlSize(.large).padding().disabled(working)
                if working {ProgressView()}
                if items.isEmpty {ContentUnavailableView("Здесь будут оригиналы",systemImage:"photo.stack",description:Text("Снимите кадр или откройте RAW, JPEG или HEIC."))}
                LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:3),count:3),spacing:3) {
                    ForEach(items) {item in
                        Button {pick(item)} label:{Thumbnail(item:item)}
                            .contextMenu {
                                ShareLink(item:item.url) {Text("Поделиться оригиналом")}
                                Button("Удалить из Luma",role:.destructive) {deleting = item}
                            }
                    }
                }
            }.navigationTitle("Плёнка").toolbar {Button("Готово") {dismiss()}}
    }
    var body: some View {
        NavigationStack {
            gallery.task {
                if pickFromPhotos && !openedPicker {
                    openedPicker = true
                    try? await Task.sleep(nanoseconds:350_000_000)
                    if !Task.isCancelled {presentImport = true}
                }
                items = await Task.detached {RollItem.list()}.value
            }
                .photosPicker(isPresented:$presentImport,selection:$selection,matching:.images,preferredItemEncoding:.current)
                .onChange(of:selection) {_,p in
                    guard let p else {return}
                    load {guard let data = try await p.loadTransferable(type:Data.self) else {throw RenderError.invalid}; return data}
                }
                .fileImporter(isPresented:$files,allowedContentTypes:[.image,.rawImage]) {result in
                    load {
                        let url = try result.get()
                        let scope = url.startAccessingSecurityScopedResource()
                        defer {if scope {url.stopAccessingSecurityScopedResource()}}
                        return try Data(contentsOf:url)
                    }
                }
                .confirmationDialog("Удалить оригинал и правки из Luma?",isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting = nil}}),titleVisibility:.visible,presenting:deleting) {item in
                    Button("Удалить",role:.destructive) {
                        do {try FileManager.default.removeItem(at:item.url); try? FileManager.default.removeItem(at:item.sidecar); items.removeAll {$0 == item}}
                        catch {message = error.localizedDescription}
                    }
                }.notice($message)
        }
    }
    private func load(_ get: @escaping () async throws -> Data) {
        working = true
        Task {
            defer {working = false; selection = nil}
            do {
                let item = try await Task.detached(priority:.userInitiated) {
                    let bytes = try await get()
                    guard let src = CGImageSourceCreateWithData(bytes as CFData,nil), let type = CGImageSourceGetType(src),
                          let ext = UTType(type as String)?.preferredFilenameExtension else {throw RenderError.invalid}
                    return try RollItem.store(bytes,ext:ext)
                }.value
                pick(item)
            } catch { message = error.localizedDescription }
        }
    }
}
struct Thumbnail: View {
    let item: RollItem
    @State private var image: UIImage?
    var body: some View {
        Color(white:0.1).aspectRatio(1,contentMode:.fit)
            .overlay { if let image {Image(uiImage:image).resizable().scaledToFill()} else {Image(systemName:"photo")} }
            .clipped()
            .overlay(alignment:.bottomLeading) {Text(item.url.pathExtension.uppercased()).font(.caption2.bold()).foregroundStyle(.white).shadow(radius:2).padding(6)}
            .task {
                image = await Task.detached {
                    let opts: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:350]
                    guard let src = CGImageSourceCreateWithURL(item.url as CFURL,nil), let cg = CGImageSourceCreateThumbnailAtIndex(src,0,opts as CFDictionary) else {return UIImage?.none}
                    return UIImage(cgImage:cg)
                }.value
            }
    }
}
