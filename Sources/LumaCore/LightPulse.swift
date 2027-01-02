import Foundation

/// A one-shot detector. Compare cells to the previous exposure, then
/// rank frames against a fixed pre-flash reference until the pulse passes.
public struct LightPulse {
    public enum Action: Equatable {case waiting, ready, retain, finish, ignore}
    public init() {}
    private var reference = [Double]()
    private var latest = [Double]()
    private var frames = 0
    private var previousTime = -1.0
    private var firstLight: Double?
    private var best = 0.0
    private var done = false
    public private(set) var maxRise = 0.0

    public mutating func process(_ levels: [Double], at now: Double) -> Action {
        guard !done, !levels.isEmpty, now.isFinite, now > previousTime else {return .ignore}
        if let firstLight, now - firstLight >= 0.12 {
            done = true
            return .finish
        }
        let gap = now - previousTime
        previousTime = now
        if levels.count != latest.count || gap > 0.20 {
            latest = levels
            frames = 1
            return .waiting
        }
        let before = firstLight == nil ? latest : reference
        defer {latest = levels}
        frames += 1
        if frames < 7 {return .waiting}
        if frames == 7 {return .ready}
        var positive = 0.0, negative = 0.0, lit = 0.0, clipped = 0.0
        for (nowValue,old) in zip(levels,before) {
            let change = nowValue-old
            positive += max(0,change)
            negative += max(0,-change)
            if change >= max(9,old*0.085) { lit += 1 }
            if nowValue >= 247 && old < 247 {clipped += 1}
        }
        let n = Double(levels.count)
        let rise = (positive-negative)/n
        maxRise = max(maxRise,rise)
        let pulse = rise >= 4 && lit/n >= 0.14 && negative < 0.22 * positive
        if !pulse {
            if firstLight != nil && rise < 2 {done = true; return .finish}
            return .ignore
        }
        if firstLight == nil {
            reference = before
            firstLight = now
        }
        let quality = (rise + 30*lit/n) / (1 + 3*clipped/n)
        if quality > best {
            best = quality
            return .retain
        }
        return .ignore
    }
}
