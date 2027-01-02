// Adapted from COSCAM (Apache-2.0), single-unit manual mode and session lifecycle.
import CoreBluetooth
import CoreMedia
import SwiftUI
import LumaCore

func host() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

final class Flash: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var devices = [CBPeripheral]()
    @Published var status = "Нет подключения"
    @Published var selected: String?
    @Published var ready = false
    @Published var busy = false
    @Published var errorText: String?
    @Published var history = [String]()
    private var central: CBCentralManager?
    private var scanning = false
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
    func scan() {
        guard peer == nil else {return}
        scanning = true
        if let central { centralManagerDidUpdateState(central) }
        else { central = CBCentralManager(delegate:self, queue:.main) }
    }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else {
            if peer != nil { close("Bluetooth отключён") }
            status = central.state == .unauthorized ? "Разрешите Bluetooth в настройках" : "Bluetooth недоступен"
            return
        }
        guard scanning else {return}
        devices = []
        status = "Поиск Godox A2…"
        central.scanForPeripherals(withServices:nil)
    }
    func stopScan() {
        scanning = false
        if central?.isScanning == true { central?.stopScan() }
    }
    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData info: [String:Any], rssi RSSI: NSNumber) {
        guard scanning, (A2.accepts(info[CBAdvertisementDataLocalNameKey] as? String ?? "") || A2.accepts(p.name ?? "")),
              !devices.contains(where: {$0.identifier == p.identifier}) else {return}
        devices.append(p)
    }
    func connect(_ p: CBPeripheral) {
        guard peer == nil, devices.contains(p), central?.state == .poweredOn else {return}
        stopScan()
        selected = p.name ?? "Godox A2"
        peer = p
        status = "Подключение…"
        log("Connect")
        central?.connect(p)
        after(12) { if !$0.started { $0.close("Таймаут подключения") } }
    }
    func close(_ reason: String = "Нет подключения") {
        stopScan()
        generation = UUID()
        if let p = peer {
            peer = nil
            p.delegate = nil
            central?.cancelPeripheralConnection(p)
            log(reason)
        }
        devices = []; selected = nil; ready = false; started = false; busy = false
        chars = [:]; count = 0; clock = A2Clock(); gate = ShotGate()
        status = reason
        if let cb = done { done = nil; errorText = reason; cb(nil) }
        planner = nil
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        if p === peer { close("Не удалось подключиться") }
    }
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        if p === peer { close("Связь с A2 потеряна") }
    }
    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        guard p === peer else {return}
        origin = host()
        p.delegate = self
        p.discoverServices(A2.services.keys.map { CBUUID(string:$0) })
    }
    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard p === peer else {return}
        guard error == nil, let services = p.services, services.count == A2.services.count else {return close("Профиль A2 недоступен")}
        for s in services {
            guard let ids = A2.services[s.uuid.uuidString] else {return close("Неизвестный сервис")}
            p.discoverCharacteristics(ids.map {CBUUID(string:$0)}, for:s)
        }
    }
    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard p === peer else {return}
        guard error == nil, let list = s.characteristics else {return close("Ошибка GATT")}
        for c in list where A2.services[s.uuid.uuidString]?.contains(c.uuid.uuidString) == true {chars[c.uuid.uuidString] = c}
        if chars.count == 5, count == 0 { subscribe(p) }
    }
    private func subscribe(_ p: CBPeripheral) {
        if count < A2.notifications.count {
            guard let c = chars[A2.notifications[count]], c.properties.contains(.notify) || c.properties.contains(.indicate) else {return close("Нет уведомлений A2")}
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
            f.refresh()
        }
    }
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        guard p === peer else {return}
        guard error == nil, c.isNotifying, count < 3, A2.notifications[count] == c.uuid.uuidString else {return close("Ошибка подписки A2")}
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
        let ok = !busy && now >= cooldown && locked
        if ready != ok {ready = ok}
        let msg = busy ? "Подготовка" : now < cooldown ? "Пауза" : locked ? "Синхронизировано" : "Синхронизация…"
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
