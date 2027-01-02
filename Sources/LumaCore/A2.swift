// Adapted for single-unit operation from COSCAM, Copyright 2026 jong-chang, Apache-2.0.
// Separate session lifetime, strict device name, manual controls, timing and debounce.
import Foundation

public enum A2 {
    public static let services = ["FFF0":["FFF1","FFF4"], "FEC0":["FEC7","FEC8"], "FFE0":["FFE1"]]
    public static let notifications = ["FFF4","FEC8","FFE1"]
    public static func accepts(_ name: String) -> Bool {
        let parts = name.uppercased().split { !$0.isLetter && !$0.isNumber }
        guard let first = parts.first else {return false}
        if ["A2","GODOXA2","GDA2"].contains(String(first)) {return true}
        return parts.count > 1 && (first == "GODOX" || first == "GD") && parts[1] == "A2"
    }
    public static func packet(_ bytes: [UInt8]) -> Data {
        var crc: UInt8 = 0
        for b in bytes {
            crc ^= b
            for _ in 0..<8 { crc = crc & 1 == 0 ? crc >> 1 : (crc >> 1) ^ 0x8c }
        }
        return Data(bytes + [crc])
    }
    public static let manual = packet([0xA0,4,1])
    public static func power(_ stops: Int) -> Data? {
        guard (0...7).contains(stops) else { return nil }
        return packet([0xA0,1,UInt8(stops * 10)])
    }
    public static func readClock(_ bytes: Data) -> UInt32? {
        guard (1...10).contains(bytes.count), bytes.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UInt32(String(decoding: bytes, as: UTF8.self))
    }
    public static func stamp(_ elapsed: Double, sync: Bool) -> Data? {
        guard elapsed.isFinite, (0..<86400).contains(elapsed) else { return nil }
        return Data("\(Int(elapsed*1000)),\(sync ? "Sync" : "Time")".utf8)
    }
}
public struct A2Clock {
    private var samples: [(time: Double, tick: UInt32)] = []
    public init() {}
    public var sampleCount: Int { samples.count }
    public mutating func record(_ tick: UInt32, at time: Double) {
        guard time.isFinite else {return}
        if let prev = samples.last {
            if tick == prev.tick { return }
            if time <= prev.time || tick < prev.tick || time - prev.time > 0.35 { samples.removeAll() }
        }
        samples.append((time,tick))
        if samples.count > 32 { samples.removeFirst() }
    }
    public func projected(at now: Double, target: Double) -> UInt32? {
        guard now.isFinite, target.isFinite, target >= now, target-now <= 0.12,
              samples.count >= 10, let first = samples.first, let last = samples.last,
              last.time-first.time >= 0.2, now >= last.time, now-last.time < 0.1 else {return nil}
        let offsets = samples.map { Double($0.tick) + (now-$0.time)*1000 }.sorted()
        let m = offsets.count/2
        let median = (offsets[m] + offsets[(offsets.count-1)/2])/2
        guard offsets.last! - offsets.first! <= 10 else {return nil}
        let result = median + (target-now)*1000
        return (0...Double(UInt32.max)).contains(result) ? UInt32(result) : nil
    }
}
public struct Phase {
    public let send: Double
    public let target: Double
    public let shutter: Double
    public init?(now: Double, pts: Double, period: Double, offsetMS: Int, denominator: Int) {
        guard now.isFinite, pts.isFinite, (0...0.18).contains(now-pts),
              (0.012...0.075).contains(period), (-18...32).contains(offsetMS),
              Exposure.sync.contains(denominator) else {return nil}
        let boundary = pts + ceil((now+0.086-pts)/period)*period
        let delay = [30:0,40:0,50:1,60:2,80:5,100:8,125:10][denominator]!
        send = boundary - 0.075
        target = boundary + 0.002 + Double(delay + offsetMS)/1000
        shutter = boundary + 0.006
    }
}
public struct ShotGate {
    public enum State {case idle, mode, power, armed, sent}
    public private(set) var state = State.idle
    public private(set) var deadline = 0.0
    public private(set) var stops = 7
    public init() {}
    public mutating func start(_ level: Int, now: Double) -> Data? {
        guard now.isFinite, state == .idle, A2.power(level) != nil else { return nil }
        stops=level; deadline=now+1; state = .mode
        return A2.manual
    }
    public mutating func ack(_ data: Data, now: Double) -> Data? {
        guard now < deadline else {return nil}
        if state == .mode && data == Data([0xA4]) {
            state = .power
            return A2.power(stops)
        }
        if state == .power && data == Data([0xA1]) { state = .armed }
        return nil
    }
    public mutating func take(_ tick: UInt32, now: Double) -> Data? {
        guard state == .armed, now < deadline else {return nil}
        state = .sent
        return Data("\(tick),Take".utf8)
    }
}
