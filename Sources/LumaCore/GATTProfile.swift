import Foundation

/// Manual firing uses the FFF0 clock and the FEC0 control pair. FFE1 is
/// report-only. Never substitute a similarly named HID or update endpoint.
public enum GATTProfile {
    public enum Link: Equatable {case unavailable, powerOnly, synchronizedCapture}
    /// Never mix services from two peripherals. The power-only variant cannot use Take.
    public static func route(_ found: [String:Set<String>], namedA2: Bool) -> Link {
        if missingChannels(found).isEmpty {return .synchronizedCapture}
        guard namedA2, let control = found["FEC0"], control.isSuperset(of:["FEC7","FEC8"]) else {return .unavailable}
        return .powerOnly
    }
    public static let mandatory: Set<String> = ["FFF0", "FEC0"]
    public static func short(_ raw: String) -> String {
        let s = raw.uppercased()
        if s.hasPrefix("0000") && (s.count == 8 || (s.count == 36 && s.hasSuffix("-0000-1000-8000-00805F9B34FB"))) {
            return String(s.dropFirst(4).prefix(4))
        }
        return s
    }
    public static func missingServices(_ ids: [String]) -> [String] {
        mandatory.subtracting(ids.map(short)).sorted()
    }
    public static func missingChannels(_ found: [String:Set<String>]) -> [String] {
        mandatory.flatMap { key in
            Set(A2.services[key] ?? []).subtracting(found[key] ?? [])
        }.sorted()
    }
    public static func notifications(_ found: [String:Set<String>]) -> [String] {
        guard missingChannels(found).isEmpty else {return []}
        return A2.notifications.filter {$0 != "FFE1" || found["FFE0"]?.contains("FFE1") == true}
    }
}
