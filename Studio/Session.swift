import Foundation

// Only a unique frame within the most recent shutter interval is eligible.
// A second shutter supersedes the first, even during asynchronous PhotoKit reads.
struct ExposureWindow {
    let start: Date
    private(set) var end: Date?
    let id = UUID()
    init(start: Date) {self.start = start}
    mutating func finish(at date: Date) {
        if end == nil, date >= start, date.timeIntervalSince(start) < 30 {end = date}
    }
    func select(_ candidates: [(String,Date)],excluding previous: String?) -> String? {
        guard let end else {return nil}
        let ids = Set(candidates.filter {
            $0.0 != previous && $0.1 >= start.addingTimeInterval(-0.15) && $0.1 <= end.addingTimeInterval(2)
        }.map {$0.0})
        return ids.count == 1 ? ids.first : nil
    }
}
