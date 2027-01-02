import Foundation

/// Discovery signals only rank candidates. A device must still expose the A2 GATT profile.
public struct Discovery {
    public enum Match: Int, Comparable {
        case other, possible, named
        public static func < (lhs: Match, rhs: Match) -> Bool { lhs.rawValue < rhs.rawValue }
    }
    public struct Entry: Equatable {
        public var name: String
        public var match: Match
        public var signal: Int?
        public var connected: Bool
        public var services: Set<String>
    }
    public static let control = Set(A2.services.keys)
    public static let query = control.union(["FFC0","1812"])
    public private(set) var entries: [UUID:Entry] = [:]
    public init() {}

    public static func classify(_ names: [String], _ services: Set<String>) -> Match {
        if names.contains(where:A2.accepts) { return .named }
        if names.contains(where: {
            let value = $0.uppercased()
            return value.contains("GODOX") || value.hasPrefix("GD") || value.hasPrefix("A2-")
        }) || !services.isDisjoint(with:control.union(["FFC0"])) { return .possible }
        // 1812 on its own is a generic HID service, not an A2 identifier.
        return .other
    }
    @discardableResult
    public mutating func observe(_ id: UUID, names: [String], services: [String],
                                 signal: Int?, connected: Bool) -> Bool {
        let old = entries[id]
        let clean = names.map { $0.trimmingCharacters(in:.whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let ids = (old?.services ?? []).union(services.map {$0.uppercased()})
        let match = max(old?.match ?? .other,Self.classify(clean,ids))
        let name = clean.first(where:A2.accepts) ?? old?.name.nonEmpty ?? clean.first ?? ""
        var db = old?.signal
        if let signal, (-126 ... -1).contains(signal), abs((db ?? 0)-signal) >= 5 || db == nil {db = signal}
        let entry = Entry(name:name,match:match,signal:db,connected:connected || old?.connected == true,services:ids)
        if old == entry {return false}
        entries[id] = entry
        return true
    }
    /// Only a single branded A2 may be selected automatically. A shared
    /// GATT service or a generic "A2" name is not an identity.
    public var soleNamed: UUID? {
        let names = entries.filter { $0.value.match == .named }
        return names.count == 1 ? names.first?.key : nil
    }
    public func automaticTarget(armed: Bool, previous: UUID?) -> UUID? {
        guard armed, let id = soleNamed, let entry = entries[id] else {return nil}
        if let previous {return previous == id ? id : nil}
        let parts = entry.name.uppercased().split { !$0.isLetter && !$0.isNumber }
        guard parts.prefix(2).elementsEqual(["GODOX","A2"]) || parts.first == "GODOXA2" else {return nil}
        return id
    }
    public static func validProfile(_ found: [String:Set<String>]) -> Bool {
        A2.services.allSatisfy { service, required in
            guard let actual = found[service] else {return false}
            return actual.isSuperset(of:required)
        }
    }
}
private extension String {
    var nonEmpty: String? {isEmpty ? nil : self}
}
