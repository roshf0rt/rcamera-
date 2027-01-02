// Adapted from COSCAM (Apache-2.0), single-unit manual mode and session lifecycle.
import CoreBluetooth
import CoreMedia
import SwiftUI
import LumaCore

func host() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

final class Flash: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var status = "Нет подключения"
    @Published private(set) var devices = DeviceList()
    var selected: UUID? {devices.active}
    var results: [Nearby] {devices.rows}
    @Published private(set) var cancelling: Set<UUID> = []
    @Published private(set) var synchronizedOnce = false
    @Published private(set) var powerOnly = false
    @Published private(set) var confirmedPower: Int?
    private var settingPower = false
    private var selectedByName = false
    @Published var ready = false
    @Published var busy = false
    @Published var errorText: String?
    @Published var history = [String]()
    private var central: CBCentralManager?
    private var peer: CBPeripheral?
    private var chars = [String:CBCharacteristic]()
    private var generation = UUID()
    private var origin = 0.0, last = 0.0, cooldown = 0.0
    private var count = 0
    private var started = false
    private var clock = A2Clock()
    private var gate = ShotGate()
    private var planner: (() -> Phase?)?
    private var done: ((Double?) -> Void)?
    private var shot = UUID()
    func log(_ msg: String) {
        history = Array((history + [String(format:"%.3f  %@",host(),msg)]).suffix(80))
    }
    private func after(_ s: Double, _ action: @escaping (Flash) -> Void) {
        let id = generation
        DispatchQueue.main.asyncAfter(deadline:.now()+max(0,s)) { [weak self] in
            guard let self, self.generation == id else {return}
            action(self)
        }
    }
    @Published private(set) var scanning = false
    private var scanID = UUID()
    private var automatic = false
    private var candidateSince: Double?
    private var lastLock = 0.0
    private var reportedSlowClock = false
    private var knownID: UUID? {
        UserDefaults.standard.string(forKey:"lastSyncedA2").flatMap { UUID(uuidString:$0) }
    }
    var single: Nearby? {
        guard selected == nil, let id = inventory.soleNamed else {return nil}
        return results.first { $0.id == id }
    }
    var needsSelection: Bool {
        selected == nil && results.contains { $0.info.match != .other }
    }
    private var inventory = Discovery()
    private var radios: [UUID:CBPeripheral] = [:]
    private var dirty = false
    private var found: [String:Set<String>] = [:]

    typealias Nearby = DeviceList.Row
    func scan(automatic: Bool = false) {
        guard peer == nil else {return}
        stopScan()
        clearResults()
        self.automatic = automatic
        candidateSince = nil
        scanning = true
        status = "Запуск Bluetooth…"
        log("Luma build " + (Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "?"))
        log("A2 scan requested · iOS \(UIDevice.current.systemVersion)")
        if let central {centralManagerDidUpdateState(central)}
        else {central = CBCentralManager(delegate:self, queue:.main)}
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("Bluetooth state \(central.state.rawValue)")
        guard central.state == .poweredOn else {
            cancelling.removeAll()
            if peer != nil {close("Bluetooth отключён",reset:true)}
            else {clearResults()}
            if central.state == .unknown || central.state == .resetting {return}
            stopScan()
            switch central.state {
            case .unauthorized: status = "Разрешите Bluetooth для Luma в настройках iOS"
            case .poweredOff: status = "Включите Bluetooth в настройках iPhone"
            default: status = "Bluetooth недоступен"
            }
            return
        }
        guard scanning else {return}
        scanID = UUID()
        let id = scanID
        status = "Поиск Godox A2…"
        let connected = central.retrieveConnectedPeripherals(withServices:Discovery.query.map {CBUUID(string:$0)})
        for p in connected {observe(p,names:[p.name ?? ""],services:[],signal:nil,connected:true)}
        log("iOS connected: \(connected.count)")
        central.scanForPeripherals(withServices:nil,options:[CBCentralManagerScanOptionAllowDuplicatesKey:true])
        publishScan(id)
        after(15) { f in
            guard f.scanning, f.scanID == id else {return}
            f.stopScan()
        }
    }
    private func publishScan(_ id: UUID) {
        guard scanning, scanID == id else {return}
        updateList()
        if let target = inventory.automaticTarget(armed:automatic, previous:knownID),
           let device = results.first(where: {$0.id == target}) {
            if candidateSince == nil {candidateSince = host()}
            if host() - (candidateSince ?? host()) >= 1.5, UIApplication.shared.applicationState == .active {
                log("One named A2, starting app link")
                connect(device)
                return
            }
        } else {candidateSince = nil}
        after(0.5) { $0.publishScan(id) }
    }
    private func updateList() {
        guard dirty else {return}
        dirty = false
        devices.update(inventory)
        if single != nil {status = "A2 найдена"}
        else if results.contains(where: {$0.info.match == .named}) {status = "Выберите A2 в списке"}
        else {status = "Поиск A2…"}
    }
    func stopScan() {
        guard scanning else {return}
        scanning = false; scanID = UUID(); automatic = false; candidateSince = nil
        if central?.isScanning == true { central?.stopScan() }
        updateList()
        let named = results.filter {$0.info.match == .named}.count
        let possible = results.filter {$0.info.match == .possible}.count
        let unnamed = results.filter {$0.info.name.isEmpty}.count
        log("Scan end: total \(results.count), named A2 \(named), candidates \(possible), unnamed \(unnamed)")
        if named == 1 {status = "A2 найдена"}
        else if named > 1 {status = "Выберите A2 в списке"}
        else if possible > 0 {status = "Возможные устройства · \(possible)"}
        else if results.isEmpty {status = "Нет устройств рядом. Проверьте питание A2."}
        else {status = "A2 не распознана · рядом \(results.count)"}
    }
    private func observe(_ p: CBPeripheral, names: [String], services: [String], signal: Int?, connected: Bool) {
        let id = p.identifier
        let previous = inventory.entries[id]?.match
        if inventory.observe(id,names:names,services:services,signal:signal,connected:connected) {
            radios[id] = p
            dirty = true
            if let entry = inventory.entries[id], entry.match != .other, previous != entry.match {
                let hints = entry.services.intersection(Discovery.query).sorted()
                log("Candidate \(entry.match) services \(hints) RSSI \(signal ?? 127)")
            }
        }
    }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData info: [String:Any], rssi RSSI: NSNumber) {
        guard scanning else {return}
        let connectable = (info[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        if connectable == false && p.state != .connected {return}
        var ids = info[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        ids += info[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? []
        if let data = info[CBAdvertisementDataServiceDataKey] as? [CBUUID:Data] {ids.append(contentsOf:data.keys)}
        let names = [info[CBAdvertisementDataLocalNameKey] as? String ?? "",p.name ?? ""]
        observe(p,names:names,services:ids.map {$0.uuidString},signal:RSSI.intValue,connected:p.state == .connected)
    }
    func connect(_ device: Nearby) {
        guard peer == nil, !cancelling.contains(device.id) else {return}
        guard let p = radios[device.id], let central, central.state == .poweredOn else {
            status = "Bluetooth недоступен. Повторите поиск."
            return
        }
        stopScan()
        guard devices.select(device.id) else {return}
        synchronizedOnce = false
        reportedSlowClock = false
        peer = p
        selectedByName = device.info.match == .named
        status = "Подключение к Luma…"
        log("Connect \(device.info.match) · iOS connected \(device.info.connected)")
        p.delegate = self
        central.connect(p)
        after(15) { f in
            if !f.started {f.close("Нет ответа A2 за 15 с. Этап — " + f.status)}
        }
    }
    private func clearResults() {
        devices = DeviceList()
        inventory = Discovery()
        radios = [:]
        dirty = false
    }
    func close(_ failure: String? = nil, reset: Bool = false) {
        let reason = failure ?? "Нет подключения"
        stopScan()
        generation = UUID()
        if let p = peer {
            peer = nil
            p.delegate = nil
            if central?.state == .poweredOn && p.state != .disconnected {
                cancelling.insert(p.identifier)
                central?.cancelPeripheralConnection(p)
            }
            log(reason)
        }
        if reset {clearResults()} else {devices.finish(error:failure)}
        found = [:]; ready = false; started = false; busy = false
        selectedByName = false; powerOnly = false; settingPower = false; confirmedPower = nil
        synchronizedOnce = false
        chars = [:]; count = 0; clock = A2Clock(); gate = ShotGate()
        readingServices = false; pendingService = nil; toRead = []; notifications = []
        status = reason
        if let cb = done { done = nil; errorText = reason; cb(nil) }
        planner = nil
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        if cancelling.remove(p.identifier) != nil {return}
        if p === peer { log("Connect failed: \(error.map {($0 as NSError).code} ?? -1)"); close("Не удалось подключиться") }
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        if cancelling.remove(p.identifier) != nil {return}
        if p === peer { close("Связь с A2 потеряна") }
    }
    private var serviceAttempts = 0
    private var readingServices = false
    private var pendingService: CBService?
    private var toRead: [CBService] = []
    private var notifications: [String] = []

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p === peer else {return}
        log("Connected, checking GATT")
        origin = host()
        p.delegate = self
        serviceAttempts = 0
        readServices(p)
    }
    private func readServices(_ p: CBPeripheral) {
        guard p === peer, p.state == .connected, !started else {return}
        serviceAttempts += 1
        status = "Чтение сервисов A2 · \(serviceAttempts)/3"
        readingServices = true
        pendingService = nil; toRead = []
        found = [:]; chars = [:]; notifications = []; count = 0
        p.discoverServices(nil)
    }
    private func retryDiscovery(_ p: CBPeripheral, _ reason: String) {
        log(reason)
        readingServices = false; pendingService = nil; toRead = []
        guard serviceAttempts < 3 else {return close(reason)}
        status = "Повторная проверка сервисов A2…"
        after(serviceAttempts == 1 ? 0.6 : 1.4) { f in f.readServices(p) }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === peer, readingServices else {return}
        readingServices = false
        let services = p.services ?? []
        let ids = services.map { GATTProfile.short($0.uuid.uuidString) }
        log("GATT \(serviceAttempts): \(ids.sorted())")
        if let err = error as NSError? {
            log("Service error \(err.domain) \(err.code)")
            return retryDiscovery(p,"iOS не прочитала сервисы A2 · \(err.code)")
        }
        let missing = GATTProfile.missingServices(ids)
        if !ids.contains("FEC0") {
            let seen = ids.isEmpty ? "нет сервисов" : ids.sorted().prefix(8).joined(separator:", ")
            return retryDiscovery(p,"Нет \(missing.joined(separator:", ")). iOS видит \(seen).")
        }
        // Keep duplicate service instances separate until a complete matching pair is found.
        toRead = services.filter { service in
            let key = GATTProfile.short(service.uuid.uuidString)
            return Discovery.control.contains(key) || (selectedByName && !missing.isEmpty && serviceAttempts == 3)
        }
        readNextService(p)
    }
    private func readNextService(_ p: CBPeripheral) {
        if let service = toRead.first {
            toRead.removeFirst()
            pendingService = service
            status = "Проверка канала \(GATTProfile.short(service.uuid.uuidString))…"
            p.discoverCharacteristics(nil, for:service)
            return
        }
        switch GATTProfile.route(found,namedA2:selectedByName) {
        case .unavailable:
            let missing = GATTProfile.missingChannels(found).joined(separator:", ")
            return retryDiscovery(p,"Нет каналов A2 с нужными свойствами · \(missing)")
        case .powerOnly:
            if serviceAttempts < 3 {return retryDiscovery(p,"FEC0 есть, проверяем каналы синхронизации")}
            settingPower = true
            notifications = ["FEC8"]
            log("FEC0 controls only. Camera trigger disabled.")
            subscribe(p)
            return
        case .synchronizedCapture: break
        }
        notifications = GATTProfile.notifications(found)
        log("Manual profile verified · notifications \(notifications)")
        subscribe(p)
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === peer, s === pendingService else {return}
        pendingService = nil
        let service = GATTProfile.short(s.uuid.uuidString)
        let list = s.characteristics ?? []
        if let err = error as NSError? {
            log("GATT \(service) error \(err.domain) \(err.code)")
            return readNextService(p)
        }
        let summary = list.map { "\(GATTProfile.short($0.uuid.uuidString))/\($0.properties.rawValue)" }
        log("GATT \(service): \(summary)")
        guard let keys = A2.services[service] else {return readNextService(p)}
        let required = Set(keys)
        var endpoints: [String:CBCharacteristic] = [:]
        for c in list {
            let key = GATTProfile.short(c.uuid.uuidString)
            guard required.contains(key) else {continue}
            let valid: Bool
            if A2.notifications.contains(key) {
                valid = c.properties.contains(.notify) || c.properties.contains(.indicate)
            } else {
                valid = c.properties.contains(.writeWithoutResponse) || (key == "FEC7" && c.properties.contains(.write))
            }
            guard valid else {continue}
            if endpoints[key] != nil {return close("Два канала \(key). Команды не отправлены.")}
            endpoints[key] = c
        }
        if Set(endpoints.keys) == required {
            guard found[service] == nil else {return close("Два профиля \(service). Команды не отправлены.")}
            found[service] = required
            for (key,value) in endpoints {chars[key] = value}
        }
        readNextService(p)
    }
    func peripheral(_ p: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard p === peer, invalidatedServices.contains(where: {
            Discovery.control.contains(GATTProfile.short($0.uuid.uuidString))
        }) else {return}
        close("iOS обновила сервисы A2. Подключитесь повторно.")
    }
    private func subscribe(_ p: CBPeripheral) {
        if count < notifications.count {
            let id = notifications[count]
            guard let c = chars[id] else {return close("Канал \(id) недоступен")}
            status = "Подписка на уведомления \(count + 1) из \(notifications.count)…"
            log("Subscribe \(id)")
            p.setNotifyValue(true, for:c)
            return
        }
        if settingPower {
            started = true
            powerOnly = true
            status = "A2 подключена · без синхронизации"
            log("FEC8 subscribed, waiting for explicit power setting")
            return
        }
        status = "Синхронизация…"
        guard write(A2.stamp(host()-origin,sync:true)) else {return close("Ошибка Sync")}
        let due = host()+0.55
        after(0.55) { f in
            guard host()-due < 0.05, f.write(A2.stamp(host()-f.origin,sync:false)) else {return f.close("Ошибка Time")}
            f.started = true
            f.last = host()
            f.lastLock = f.last
            f.log("Sync and initial Time sent")
            f.refresh()
        }
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        let id = GATTProfile.short(c.uuid.uuidString)
        guard p === peer, chars[id] === c else {return}
        if error != nil || !c.isNotifying {
            log("Notify \(id) error \(error.map {($0 as NSError).code} ?? -1)")
            if id != "FFE1" {return close("Сбой подписки на \(id)")}
            log("Optional report unavailable")
        }
        guard count < notifications.count, notifications[count] == id else {return}
        count += 1
        subscribe(p)
    }
    private func write(_ data: Data?, _ id: String = "FFF1") -> Bool {
        guard let data, let p = peer, p.state == .connected, let c = chars[id],
              !settingPower || id == "FEC7" else {return false}
        let type: CBCharacteristicWriteType
        if c.properties.contains(.writeWithoutResponse) {
            guard p.canSendWriteWithoutResponse else {return false}
            type = .withoutResponse
        } else if id == "FEC7", c.properties.contains(.write) {
            type = .withResponse
        } else {return false}
        guard data.count <= p.maximumWriteValueLength(for:type) else {return false}
        p.writeValue(data, for:c, type:type)
        return true
    }
    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        guard p === peer, chars["FEC7"] === c, let error else {return}
        log("FEC7 write failed: \((error as NSError).code)")
        close("Вспышка отклонила запись мощности")
    }
    func applyPower(_ stops: Int) {
        guard powerOnly, settingPower, !busy, started, selectedByName,
              UIApplication.shared.applicationState == .active else {return}
        gate = ShotGate()
        confirmedPower = nil
        guard let command = gate.start(stops,now:host()), write(command,"FEC7") else {
            return close("Не удалось задать режим M")
        }
        busy = true
        status = "Ожидание подтверждения A2…"
        log("Manual setting only · 1/\(1 << stops)")
        shot = UUID()
        let id = shot
        after(1) { f in
            if f.shot == id && f.busy {
                f.close("A2 не подтвердила настройку. Для съёмки откройте Godox Camera.")
            }
        }
    }
    private func refresh() {
        let now = host()
        guard now-last < 4 else {return close("Нет сигнала часов A2")}
        let locked = clock.projected(at:now,target:now) != nil
        if locked {
            lastLock = now
            reportedSlowClock = false
            if !synchronizedOnce, let peer {
                synchronizedOnce = true
                UserDefaults.standard.set(peer.identifier.uuidString,forKey:"lastSyncedA2")
                log("A2 clock locked")
            }
        } else if now-lastLock > 6 && !reportedSlowClock {
            reportedSlowClock = true
            log("Clock unstable · samples \(clock.sampleCount), latest age \(Int((now-last)*1000)) ms")
        }
        let ok = !busy && now >= cooldown && locked
        if ready != ok {ready = ok}
        let msg = busy ? "Подготовка" : now < cooldown ? "Пауза" : locked ? "Синхронизировано" : reportedSlowClock ? "Связь есть · часы нестабильны" : "Синхронизация…"
        if status != msg {status = msg}
        after(0.1) { $0.refresh() }
    }
    func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        let now = host()
        let key = GATTProfile.short(c.uuid.uuidString)
        guard p === peer, chars[key] === c, started else {return}
        if settingPower && key != "FEC8" {return}
        if key == "FFE1" && error != nil {return}
        guard error == nil, let data = c.value else {return close("Ошибка ответа A2")}
        switch key {
        case "FFF4":
            guard let t = A2.readClock(data) else {return}
            last = now
            clock.record(t,at:now)
            if p.canSendWriteWithoutResponse { _ = write(A2.stamp(host()-origin,sync:false)) }
        case "FFE1" where data.count == 19 && data.starts(with:[0xa1,0xb2]):
            log("FFE1 report (19 bytes)")
        case "FEC8" where busy:
            log("FEC8 response length \(data.count)")
            let old = gate.state
            if let level = gate.ack(data,now:now) {
                log("Mode ACK")
                guard write(level,"FEC7") else {return close("Мощность не задана")}
            } else if old == .power && gate.state == .armed {
                log("Power ACK")
                if settingPower {
                    confirmedPower = gate.stops
                    gate = ShotGate()
                    busy = false
                    status = "Мощность подтверждена · без синхронизации"
                    return
                }
                let plan = planner?()
                guard planner == nil || plan != nil else {return close("Нет свежего кадра")}
                let id = shot
                after((plan?.send ?? now)-host()) { f in
                    guard f.shot == id, f.busy else {return}
                    let n = host()
                    let target = plan?.target ?? (n+0.078)
                    guard n-(plan?.send ?? now) <= 0.008, UIApplication.shared.applicationState == .active,
                          let tick = f.clock.projected(at:n,target:target), let cmd = f.gate.take(tick,now:n),
                          f.write(cmd) else {return f.close("Пропущено окно синхронизации")}
                    f.cooldown = n + (f.gate.stops <= 2 ? 4 : 2)
                    f.busy = false
                    let cb = f.done
                    f.done = nil; f.planner = nil
                    cb?(plan?.shutter ?? target)
                    f.log("Take \(tick), 1/\(1 << f.gate.stops), Δ \(Int((target-n)*1000)) ms")
                }
            }
        default: break
        }
    }
    func fire(_ stops: Int, plan: (() -> Phase?)? = nil, completion: @escaping (Double?) -> Void = {_ in}) {
        let n = host()
        guard !settingPower, ready, n >= cooldown, !busy, clock.projected(at:n,target:n) != nil else {
            errorText = "Дождитесь синхронизации A2"; completion(nil); return
        }
        gate = ShotGate()
        guard let mode = gate.start(stops,now:n), write(mode,"FEC7") else {
            close("Ошибка режима M"); errorText = status; completion(nil); return
        }
        busy = true; ready = false; planner = plan; done = completion
        let id = UUID(); shot = id
        after(1) { if $0.shot == id && $0.busy { $0.close("A2 не подтвердила настройки") } }
    }
}

extension DeviceList.Row {
        var title: String {
            let name = info.name.isEmpty ? "Без имени" : info.name
            return "\(name) · \(id.uuidString.suffix(4))"
        }
        var detail: String {
            var fields: [String] = []
            if info.connected {fields.append("Видна в iOS")}
            if let signal = info.signal {fields.append("\(signal) dBm")}
            let hints = info.services.intersection(Discovery.query).sorted()
            if !hints.isEmpty {fields.append(hints.joined(separator:" / "))}
            if info.match != .named {fields.append("Проверить профиль")}
            return fields.joined(separator:"  ·  ")
        }
    }
