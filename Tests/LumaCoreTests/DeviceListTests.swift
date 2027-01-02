import XCTest
@testable import LumaCore

final class DeviceListTests: XCTestCase {
    let a = UUID(), b = UUID()
    func scanned() -> DeviceList {
        var scan = Discovery()
        scan.observe(a,names:["Godox-A2-1234"],services:[],signal:nil,connected:true)
        scan.observe(b,names:["Godox-A2-5555"],services:["FFC0"],signal:-64,connected:false)
        for _ in 0..<114 {
            scan.observe(UUID(),names:[],services:[],signal:-81,connected:false)
        }
        var state = DeviceList()
        state.update(scan)
        return state
    }

    func testRowsStayWhileConnectingAndAfterDisconnect() {
        var state = scanned()
        let order = state.rows.map(\.id)
        XCTAssertEqual(order.count,116)
        XCTAssertTrue(state.select(a))
        state.update(Discovery())
        XCTAssertFalse(state.select(b))
        XCTAssertEqual(state.active,a)
        XCTAssertEqual(state.rows.map(\.id),order)
        state.finish()
        XCTAssertNil(state.active)
        XCTAssertNil(state.failed)
        XCTAssertEqual(state.rows.map(\.id),order)
        XCTAssertTrue(state.select(b))
    }
    func testFailureCanBeRetriedWithoutRescanning() {
        var state = scanned()
        let order = state.rows.map(\.id)
        XCTAssertTrue(state.select(a))
        state.finish(error:"Timeout")
        XCTAssertEqual(state.failed,a)
        XCTAssertEqual(state.failure,"Timeout")
        XCTAssertNil(state.active)
        XCTAssertEqual(state.rows.map(\.id),order)
        XCTAssertTrue(state.select(a))
        XCTAssertNil(state.failed)
        XCTAssertNil(state.failure)
    }
    func testUnlistedAndDuplicateSelectionsAreIgnored() {
        var state = scanned()
        XCTAssertFalse(state.select(UUID()))
        XCTAssertTrue(state.select(a))
        XCTAssertFalse(state.select(a))
        XCTAssertEqual(state.active,a)
    }
}
