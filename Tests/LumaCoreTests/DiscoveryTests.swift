import XCTest
@testable import LumaCore

final class DiscoveryTests: XCTestCase {
    func testNames() {
        for name in ["Godox-A2-12FC","GodoxA2_0012","GD A2","gdA2-00","  a2 – 3456"] {
            XCTAssertEqual(Discovery.classify([name],[]),.named)
        }
        for name in ["Godox-A20","GodoxA200","GD-A1","Other-A2","A20"] {
            XCTAssertNotEqual(Discovery.classify([name],[]),.named)
        }
    }
    func testServiceHints() {
        XCTAssertEqual(Discovery.classify([],["1812"]),.other)
        XCTAssertEqual(Discovery.classify([],["1812","FFC0"]),.possible)
        XCTAssertEqual(Discovery.classify([],["FEC0"]),.possible)
        XCTAssertEqual(Discovery.classify(["Godox"],[]),.possible)
        XCTAssertEqual(Discovery.classify([],[]),.other)
    }
    func testLateScanResponse() throws {
        let id = UUID()
        var scan = Discovery()
        XCTAssertTrue(scan.observe(id,names:[],services:["1812"],signal:127,connected:false))
        XCTAssertNil(scan.entries[id]?.signal)
        scan.observe(id,names:[],services:["ffc0"],signal:-55,connected:false)
        XCTAssertEqual(scan.entries[id]?.match,.possible)
        scan.observe(id,names:["A2-12FC"],services:[],signal:-54,connected:false)
        scan.observe(id,names:["Unknown"],services:[],signal:nil,connected:true)
        XCTAssertFalse(scan.observe(id,names:[],services:[],signal:-53,connected:false))
        let result = try XCTUnwrap(scan.entries[id])
        XCTAssertEqual(scan.entries.count,1)
        XCTAssertTrue(result.connected)
        XCTAssertEqual(result.name,"A2-12FC")
        XCTAssertEqual(result.match,.named)
        XCTAssertEqual(result.services,["1812","FFC0"])
    }
    func testIncompleteProfile() {
        var profile = A2.services.mapValues {Set($0)}
        profile["1812"] = []
        XCTAssertTrue(Discovery.validProfile(profile))
        profile["FEC0"] = ["FEC7"]
        XCTAssertFalse(Discovery.validProfile(profile))
        XCTAssertFalse(Discovery.validProfile(["1812":[],"FFC0":[]]))
    }
}

extension DiscoveryTests {
    func testOneSystemConnectedGodoxWithUnrelatedBLE() {
        let id = UUID()
        var scan = Discovery()
        scan.observe(id,names:["Godox-A2-12FC"],services:[],signal:nil,connected:true)
        scan.observe(UUID(),names:["Other-camera"],services:["FFF0"],signal:-94,connected:false)
        for _ in 0..<114 {scan.observe(UUID(),names:[],services:[],signal:-74,connected:false)}
        XCTAssertEqual(scan.soleNamed,id)
        XCTAssertEqual(scan.automaticTarget(armed:true,previous:nil),id)
        XCTAssertNil(scan.automaticTarget(armed:false,previous:nil))
        XCTAssertNil(scan.automaticTarget(armed:true,previous:UUID()))
        XCTAssertEqual(scan.automaticTarget(armed:true,previous:id),id)
    }
    func testNoAutomaticChoiceForMultipleOrUnverifiedDevices() {
        var scan = Discovery()
        let id = UUID()
        scan.observe(id,names:[],services:["FFC0","1812"],signal:-32,connected:true)
        XCTAssertNil(scan.automaticTarget(armed:true,previous:nil))
        scan.observe(id,names:["A2"],services:[],signal:-32,connected:true)
        XCTAssertNil(scan.automaticTarget(armed:true,previous:nil))
        scan.observe(id,names:["Godox-A2-1234"],services:[],signal:-33,connected:true)
        XCTAssertEqual(scan.automaticTarget(armed:true,previous:nil),id)
        scan.observe(UUID(),names:["Godox-A2-2345"],services:[],signal:-99,connected:false)
        XCTAssertNil(scan.soleNamed)
        XCTAssertNil(scan.automaticTarget(armed:true,previous:id))
    }
}
