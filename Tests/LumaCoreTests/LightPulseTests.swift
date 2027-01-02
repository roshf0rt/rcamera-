import XCTest
@testable import LumaCore

final class LightPulseTests: XCTestCase {
    let grey = Array(repeating:60.0,count:100)
    func warmed() -> LightPulse {
        var detector = LightPulse()
        for i in 0...6 {
            XCTAssertEqual(detector.process(grey,at:Double(i)/30),i == 6 ? .ready : .waiting)
        }
        return detector
    }
    func testOneBrightFrameIsSavedOnce() {
        var d = warmed()
        XCTAssertEqual(d.process(grey.map {$0+40},at:0.23),.retain)
        XCTAssertEqual(d.process(grey,at:0.26),.finish)
        XCTAssertEqual(d.process(grey.map {$0+50},at:0.3),.ignore)
    }
    func testSelectsStrongestFrameAndAvoidsClipping() {
        var d = warmed()
        XCTAssertEqual(d.process(grey.map {$0+20},at:0.23),.retain)
        XCTAssertEqual(d.process(grey.map {$0+90},at:0.26),.retain)
        XCTAssertEqual(d.process(grey.map {_ in 250},at:0.29),.ignore)
        XCTAssertEqual(d.process(grey.map {$0+45},at:0.36),.finish)
    }
    func testRejectsSlowChangesLocalGlareAndMotion() {
        var d = warmed()
        XCTAssertEqual(d.process((0..<100).map {$0<4 ? 255 : 60},at:0.23),.ignore)
        XCTAssertEqual(d.process(grey,at:0.26),.ignore)
        XCTAssertEqual(d.process((0..<100).map {$0<50 ? 110 : 10},at:0.29),.ignore)
        XCTAssertEqual(d.process(grey,at:0.32),.ignore)
        for i in 1...25 {
            XCTAssertEqual(d.process(grey.map {$0+Double(i)*2},at:0.32+Double(i)/30),.ignore)
        }
    }
    func testRestartsAfterGap() {
        var d = warmed()
        XCTAssertEqual(d.process(grey.map {$0+50},at:1.10),.waiting)
        XCTAssertEqual(d.process(grey,at:1.09),.ignore)
    }
}
