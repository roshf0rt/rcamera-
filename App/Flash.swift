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
        synchronizedOnce = false
        chars = [:]; count = 0; clock = A2Clock(); gate = ShotGate()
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
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p === peer else {return}
        status = "Проверка профиля A2…"
        log("Connected, checking GATT")
        origin = host()
        p.delegate = self
        p.discoverServices(A2.services.keys.map { CBUUID(string:$0) })
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === peer else {return}
        let services = (p.services ?? []).filter {Discovery.control.contains($0.uuid.uuidString)}
        let ids = Set(services.map {$0.uuid.uuidString})
        log("GATT: \(ids.sorted())")
        guard error == nil, ids == Discovery.control, services.count == ids.count else {
            return close("Профиль A2 не найден. Выберите другое устройство.")
        }
        status = "Проверка каналов A2…"
        for s in services {
            let required = A2.services[s.uuid.uuidString] ?? []
            p.discoverCharacteristics(required.map {CBUUID(string:$0)}, for:s)
        }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === peer, found[s.uuid.uuidString] == nil else {return}
        guard error == nil, let list = s.characteristics else {return close("Ошибка GATT")}
        let service = s.uuid.uuidString
        found[service] = Set(list.map {$0.uuid.uuidString})
        for c in list where A2.services[service]?.contains(c.uuid.uuidString) == true {chars[c.uuid.uuidString] = c}
        guard found.count == A2.services.count else {return}
        guard Discovery.validProfile(found),
              chars["FFF1"]?.properties.contains(.writeWithoutResponse) == true,
              chars["FEC7"]?.properties.contains(.writeWithoutResponse) == true else {
            return close("Неполный профиль A2. Команды не отправлены.")
        }
        log("A2 profile verified")
        subscribe(p)
    }
    private func subscribe(_ p: CBPeripheral) {
        if count < A2.notifications.count {
            guard let c = chars[A2.notifications[count]], c.properties.contains(.notify) || c.properties.contains(.indicate) else {return close("Нет уведомлений A2")}
            status = "Подписка на уведомления \(count + 1) из \(A2.notifications.count)…"
            log("Subscribe \(c.uuid.uuidString)")
            p.setNotifyValue(true, for:c)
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
        guard p === peer else {return}
        guard error == nil, c.isNotifying else {
            log("Notify \(c.uuid.uuidString) error \(error.map {($0 as NSError).code} ?? -1)")
            return close("Сбой подписки на \(c.uuid.uuidString)")
        }
        guard count < A2.notifications.count, A2.notifications[count] == c.uuid.uuidString else {return}
        count += 1
        subscribe(p)
    }
    private func write(_ data: Data?, _ id: String = "FFF1") -> Bool {
        guard let data, let p = peer, p.state == .connected, let c = chars[id],
              c.properties.contains(.writeWithoutResponse), p.canSendWriteWithoutResponse,
              data.count <= p.maximumWriteValueLength(for:.withoutResponse) else {return false}
        p.writeValue(data, for:c, type:.withoutResponse)
        return true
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
        guard p === peer, chars[c.uuid.uuidString] === c, started else {return}
        guard error == nil, let data = c.value else {return close("Ошибка ответа A2")}
        switch c.uuid.uuidString {
        case "FFF4":
            guard let t = A2.readClock(data) else {return}
            last = now
            clock.record(t,at:now)
            if p.canSendWriteWithoutResponse { _ = write(A2.stamp(host()-origin,sync:false)) }
        case "FFE1" where data.count == 19 && data.starts(with:[0xa1,0xb2]):
            log("FFE1 report (19 bytes)")
        case "FEC8" where busy:
            let old = gate.state
            if let level = gate.ack(data,now:now) {
                log("Mode ACK")
                guard write(level,"FEC7") else {return close("Мощность не задана")}
            } else if old == .power && gate.state == .armed {
                log("Power ACK")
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
        guard ready, n >= cooldown, !busy, clock.projected(at:n,target:n) != nil else {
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
