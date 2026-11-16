import XCTest
@testable import Rick

final class QuitGateTests: XCTestCase {
    func testFirstRequestStartsShutdownAndHoldsTheReply() {
        var gate = QuitGate()
        XCTAssertEqual(gate.request(), .shutDown)
    }

    func testRequestsDuringShutdownWait() {
        var gate = QuitGate()
        _ = gate.request()
        XCTAssertEqual(gate.request(), .wait)
        XCTAssertEqual(gate.request(), .wait)
    }

    func testRequestAfterShutdownProceeds() {
        var gate = QuitGate()
        _ = gate.request()
        _ = gate.shutdownEnded()
        XCTAssertEqual(gate.request(), .proceed)
    }

    func testShutdownEndAnswersEveryHeldRequest() {
        var gate = QuitGate()
        _ = gate.request()
        _ = gate.request()
        XCTAssertEqual(gate.shutdownEnded(), 2)
    }
}
