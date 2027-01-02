import XCTest
@testable import LumaCore

final class RemoteButtonTests: XCTestCase {
    func testOneShotPerPress() {
        var key = RemoteButton()
        XCTAssertTrue(key.receive(.down,now:1,enabled:true))
        XCTAssertFalse(key.receive(.down,now:1.6,enabled:true))
        XCTAssertFalse(key.receive(.up,now:1.7,enabled:true))
        XCTAssertTrue(key.receive(.down,now:2,enabled:true))
    }
    func testReleaseOnlyAndBounce() {
        var key = RemoteButton()
        XCTAssertTrue(key.receive(.up,now:1,enabled:true))
        XCTAssertFalse(key.receive(.up,now:1.05,enabled:true))
        XCTAssertTrue(key.receive(.up,now:2,enabled:true))
    }
    func testInactiveAndCancelled() {
        var key = RemoteButton()
        XCTAssertFalse(key.receive(.cancel,now:0,enabled:true))
        XCTAssertFalse(key.receive(.down,now:1,enabled:false))
        XCTAssertFalse(key.receive(.up,now:1.1,enabled:false))
        XCTAssertFalse(key.receive(.down,now:.nan,enabled:true))
        XCTAssertTrue(key.receive(.down,now:2,enabled:true))
    }
}
