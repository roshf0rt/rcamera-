import XCTest
@testable import LumaCore

final class ExposureTests: XCTestCase {
    func testAutoAndManualReturnAfterFlash() {
        for isManual in [false,true] {
            func current(_ armed: Bool) -> Exposure {
                Exposure(armed:armed,ambientManual:isManual,ambientSpeed:4000,ambientISO:54,flashSpeed:30,flashISO:100)
            }
            XCTAssertTrue(current(true).manual)
            XCTAssertEqual(current(true).speed,30)
            XCTAssertEqual(current(true).iso,100)
            XCTAssertEqual(current(false).manual,isManual)
            XCTAssertEqual(current(false).speed,4000)
            XCTAssertEqual(current(false).iso,54)
        }
    }
    func testDaylight() throws {
        let v = try XCTUnwrap(Exposure.match(seconds:1.0/3500,iso:54,range:54...2000,speeds:Exposure.ambient))
        XCTAssertEqual(v.0,4000)
        XCTAssertEqual(v.1 / Double(v.0),54/3500.0,accuracy:0.0002)
        XCTAssertNil(Exposure.match(seconds:0,iso:54,range:54...2000,speeds:Exposure.ambient))
        XCTAssertFalse(Exposure.sync.contains(4000))
    }
}
