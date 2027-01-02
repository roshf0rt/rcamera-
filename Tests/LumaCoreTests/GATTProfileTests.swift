import XCTest
@testable import LumaCore

final class GATTProfileTests: XCTestCase {
    let manual: [String:Set<String>] = ["FFF0":["FFF1","FFF4"], "FEC0":["FEC7","FEC8"]]

    func testStandardBluetoothAliases() {
        let full = "0000fff0-0000-1000-8000-00805f9b34fb"
        XCTAssertEqual(GATTProfile.short(full),"FFF0")
        XCTAssertTrue(GATTProfile.missingServices([full,"0000fec0","1812"]).isEmpty)
        XCTAssertEqual(GATTProfile.missingServices(["1812","FFC0"]),["FEC0","FFF0"])
        XCTAssertNotEqual(GATTProfile.short("0000FFF0-AAAA-1000-8000-00805F9B34FB"),"FFF0")
    }
    func testOptionalReportService() {
        XCTAssertTrue(Discovery.validProfile(manual))
        XCTAssertEqual(GATTProfile.notifications(manual),["FFF4","FEC8"])
        var profile = manual
        profile["FFE0"] = ["FFE1"]
        XCTAssertEqual(GATTProfile.notifications(profile),["FFF4","FEC8","FFE1"])
    }
    func testMissingAndMisplacedRequiredChannels() {
        for (service,channels) in manual {
            for id in channels {
                var incomplete = manual
                incomplete[service]?.remove(id)
                incomplete["FFC0"] = [id]
                XCTAssertFalse(Discovery.validProfile(incomplete))
                XCTAssertEqual(GATTProfile.missingChannels(incomplete),[id])
                XCTAssertTrue(GATTProfile.notifications(incomplete).isEmpty)
            }
        }
    }
}

extension GATTProfileTests {
    func testReportedFEC0WithoutFFF0() {
        let control: [String:Set<String>] = ["FEC0":["FEC7","FEC8"]]
        XCTAssertEqual(GATTProfile.missingServices(["FEC0"]),["FFF0"])
        XCTAssertEqual(GATTProfile.route(control,namedA2:true),.powerOnly)
        XCTAssertEqual(GATTProfile.route(control,namedA2:false),.unavailable)
        XCTAssertEqual(GATTProfile.route(["FEC0":["FEC7"]],namedA2:true),.unavailable)
        XCTAssertEqual(GATTProfile.route(["FEC0":["FEC8"]],namedA2:true),.unavailable)
        XCTAssertFalse(GATTProfile.notifications(control).contains("FFF4"))
        XCTAssertEqual(GATTProfile.route(manual,namedA2:true),.synchronizedCapture)
    }
}
