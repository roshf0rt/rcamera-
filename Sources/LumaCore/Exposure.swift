import Foundation

public struct Exposure: Equatable {
    public static let sync = [30,40,50,60,80,100,125]
    public static let ambient = sync + [160,200,250,320,400,500,640,800,1000,1250,1600,2000,2500,3200,4000,5000,6400,8000,10000,12500,16000,20000,25000,32000,40000,50000,64000]
    public let manual: Bool
    public let speed: Int
    public let iso: Double
    public init(armed: Bool, ambientManual: Bool, ambientSpeed: Int, ambientISO: Double, flashSpeed: Int, flashISO: Double) {
        manual = armed || ambientManual
        speed = armed ? (Self.sync.contains(flashSpeed) ? flashSpeed : 30) : ambientSpeed
        iso = armed ? flashISO : ambientISO
    }
    /// Preserve the AE exposure product when switching to the nearest supported manual stop.
    public static func match(seconds: Double, iso: Double, range: ClosedRange<Double>, speeds: [Int]) -> (Int,Double)? {
        guard seconds.isFinite, seconds > 0, iso.isFinite, iso > 0, range.lowerBound > 0 else {return nil}
        func score(_ speed: Int) -> Double {
            let ideal = iso*seconds*Double(speed)
            let limited = min(max(ideal,range.lowerBound),range.upperBound)
            return 10*abs(log2(ideal/limited))+abs(log2(seconds*Double(speed)))
        }
        guard let speed = speeds.filter({$0>0}).min(by:{score($0)<score($1)}) else {return nil}
        return (speed,min(max((iso*seconds*Double(speed)).rounded(),range.lowerBound),range.upperBound))
    }
}
