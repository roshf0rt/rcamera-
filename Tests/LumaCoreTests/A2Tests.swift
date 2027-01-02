import XCTest
@testable import LumaCore
final class A2Tests: XCTestCase {
    func testNames() {
        for n in ["Godox-A2-12FC","GODOX A2","a2"] {XCTAssertTrue(A2.accepts(n))}
        for n in ["A20","Godox-A1","Other-A2",""] {XCTAssertFalse(A2.accepts(n))}
    }
    func testPackets() {
        XCTAssertEqual(A2.manual, Data([160,4,1,147]))
        XCTAssertEqual(A2.power(7), Data([160,1,70,169]))
        XCTAssertNil(A2.power(-1)); XCTAssertNil(A2.power(8))
        XCTAssertEqual(A2.readClock(Data("123".utf8)),123)
        for s in ["-3","4294967296","1,Time",""] {XCTAssertNil(A2.readClock(Data(s.utf8)))}
        XCTAssertEqual(A2.stamp(0.55,sync:false),Data("550,Time".utf8))
    }
    func testOrder() {
        var gate=ShotGate()
        XCTAssertNotNil(gate.start(7,now:0))
        XCTAssertNil(gate.ack(Data([161]),now:0.1))
        XCTAssertNil(gate.take(42,now:0.1))
        XCTAssertEqual(gate.ack(Data([164]),now:0.2), A2.power(7))
        _=gate.ack(Data([161]),now:0.3)
        XCTAssertEqual(gate.take(500,now:0.4),Data("500,Take".utf8))
        XCTAssertNil(gate.take(500,now:0.41))
    }
    func testStaleACK() {
        var gate=ShotGate()
        _=gate.start(1,now:10);_=gate.ack(Data([164]),now:11.2);_=gate.ack(Data([161]),now:11.3)
        XCTAssertNil(gate.take(3,now:11.4))
    }
    func testClock() {
        var clock=A2Clock()
        for i in 0...12 {clock.record(UInt32(i*30),at:Double(i)*0.03)}
        XCTAssertEqual(Double(clock.projected(at:0.37,target:0.44) ?? 0),440,accuracy:1)
        XCTAssertNil(clock.projected(at:0.6,target:0.62))
        clock.record(7,at:0.39); XCTAssertNil(clock.projected(at:0.4,target:0.42))
    }
    func testPhase() throws {
        let p=try XCTUnwrap(Phase(now:1,pts:0.96,period:1.0/30,offsetMS:0,denominator:60))
        XCTAssertEqual(p.shutter-p.send,0.081,accuracy:0.00001)
        XCTAssertEqual(p.target-p.send,0.079,accuracy:0.00001)
        XCTAssertNil(Phase(now:2,pts:1,period:0.033,offsetMS:0,denominator:30))
    }
}

extension A2Tests {
    func testCalibrationWindow() throws {
        for speed in [30,40,50,60,80,100,125] {
            for offset in [-18,0,32] {
                let p = try XCTUnwrap(Phase(now:5, pts:4.969, period:1.0/30, offsetMS:offset, denominator:speed))
                XCTAssertTrue((0.05...0.12).contains(p.target-p.send))
                XCTAssertTrue(p.send > 5)
                XCTAssertEqual(p.shutter-p.send,0.081,accuracy:1e-8)
            }
        }
        XCTAssertNil(Phase(now:5,pts:5.1,period:1.0/30,offsetMS:0,denominator:30))
        XCTAssertNil(Phase(now:5,pts:4.99,period:1.0/30,offsetMS:33,denominator:30))
    }
    func testJitterRejectsTakeAndRecovers() {
        var clock = A2Clock()
        for i in 0...13 {clock.record(UInt32(30*i),at:Double(i)*0.03)}
        clock.record(420,at:0.437)
        XCTAssertNil(clock.projected(at:0.438,target:0.5))
        for i in 15...48 {clock.record(UInt32(30*i),at:Double(i)*0.03)}
        XCTAssertNotNil(clock.projected(at:1.441,target:1.52))
        XCTAssertNil(clock.projected(at:1.441,target:1.7))
    }
}
