import XCTest
@testable import CameraCore

final class GallerySwipeTests: XCTestCase {
    private func drag(_ dx: CGFloat, _ dy: CGFloat = 0, index: Int = 1, count: Int = 3,
                      predicted: CGSize? = nil, blocked: Bool = false) -> GallerySwipe.Result {
        var swipe = GallerySwipe()
        let translation = CGSize(width: dx, height: dy)
        swipe.update(translation: translation, width: 390, index: index, count: count, blocked: blocked)
        return swipe.end(predicted: predicted ?? translation, width: 390, index: index, count: count)
    }

    func testSwipeEachWayFromMiddleAndAtEdges() {
        XCTAssertEqual(drag(-120, 25), .page(2))
        XCTAssertEqual(drag(110, -15), .page(0))
        XCTAssertEqual(drag(-260, index: 0), .page(1))
        XCTAssertEqual(drag(280, index: 2), .page(1))
        XCTAssertEqual(drag(-450, index: 2), .stay)
        XCTAssertEqual(drag(450, index: 0), .stay)
        XCTAssertEqual(drag(-200, index: 0, count: 1), .stay)
        XCTAssertEqual(drag(200, index: 0, count: 0), .stay)
    }

    func testFlickMovesOnePageAndSmallDragsSnapBack() {
        XCTAssertEqual(drag(-32, predicted: CGSize(width: -220, height: 45)), .page(2))
        XCTAssertEqual(drag(42, predicted: CGSize(width: 720, height: 30)), .page(0))
        XCTAssertEqual(drag(35), .stay)
        XCTAssertEqual(drag(-45, predicted: CGSize(width: 180, height: 30)), .stay)
    }

    func testHorizontalGestureCannotTurnIntoDismissal() {
        var swipe = GallerySwipe()
        swipe.update(translation: CGSize(width: -14, height: 5), width: 390, index: 0, count: 3, blocked: false)
        let end = CGSize(width: -126, height: 230)
        swipe.update(translation: end, width: 390, index: 0, count: 3, blocked: false)
        XCTAssertEqual(swipe.y, 0)
        XCTAssertEqual(swipe.end(predicted: end, width: 390, index: 0, count: 3), .page(1))
    }

    func testPanZoomOrScrubCannotPageOrDismiss() {
        XCTAssertEqual(drag(-190, blocked: true), .stay)
        XCTAssertEqual(drag(0, 170, blocked: true), .stay)
        var swipe = GallerySwipe()
        let delta = CGSize(width: 200, height: 0)
        for blocked in [false, true, false] {
            swipe.update(translation: delta, width: 390, index: 1, count: 3, blocked: blocked)
        }
        XCTAssertEqual(swipe.x, 0)
        XCTAssertEqual(swipe.end(predicted: delta, width: 390, index: 1, count: 3), .stay)
    }

    func testOnlyDownwardPullDismisses() {
        XCTAssertEqual(drag(10, 170), .dismiss)
        XCTAssertEqual(drag(10, 35, predicted: CGSize(width: 0, height: 480)), .dismiss)
        XCTAssertEqual(drag(-5, 40), .stay)
        XCTAssertEqual(drag(-4, -180), .stay)
    }
}
