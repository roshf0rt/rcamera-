import Foundation

/// The scan snapshot and the connection have different lifetimes.
/// Keep the same rows (including disclosure children) through a connection attempt.
public struct DeviceList {
    public struct Row: Identifiable {
        public let id: UUID
        public let info: Discovery.Entry
    }
    public private(set) var rows: [Row] = []
    public private(set) var active: UUID?
    public private(set) var failed: UUID?
    public private(set) var failure: String?
    public init() {}

    public mutating func update(_ scan: Discovery) {
        guard active == nil else {return}
        rows = scan.entries.map { Row(id:$0.key,info:$0.value) }.sorted {
            if $0.info.match != $1.info.match {return $0.info.match > $1.info.match}
            if $0.info.connected != $1.info.connected {return $0.info.connected}
            return $0.id.uuidString < $1.id.uuidString
        }
    }
    public mutating func select(_ id: UUID) -> Bool {
        guard active == nil, rows.contains(where: {$0.id == id}) else {return false}
        active = id
        failed = nil
        failure = nil
        return true
    }
    public mutating func finish(error: String? = nil) {
        failed = error == nil ? nil : active
        failure = error
        active = nil
    }
}
