@testable import Rick
import RDesign
import XCTest

final class RickMarkTests: XCTestCase {
    private let lowHeavy: [Float] = [1, 0.8, 0.6, 0.4, 0.3, 0.2, 0.1, 0]
    private let highHeavy: [Float] = [0, 0.1, 0.2, 0.3, 0.4, 0.6, 0.8, 1]

    func testRowIsSymmetricForEveryDotCount() {
        for dots in 1 ... 9 {
            let row = RickMarkState.centerOut(lowHeavy, dots: dots)
            XCTAssertEqual(row.count, dots)
            XCTAssertEqual(row, row.reversed(), "\(dots) dots")
        }
    }

    func testMiddleIsTallestAndLevelsNeverRiseTowardTheEdgesForOddAndEvenCounts() {
        for bands in [lowHeavy, highHeavy, [Float](repeating: 0.5, count: 8), [0.9]] {
            for dots in 1 ... 9 {
                let row = RickMarkState.centerOut(bands, dots: dots)
                for dot in 0 ..< dots - 1 {
                    let (near, far) = RickMarkState.distance(of: dot, dots: dots) <= RickMarkState.distance(of: dot + 1, dots: dots) ? (dot, dot + 1) : (dot + 1, dot)
                    XCTAssertGreaterThanOrEqual(row[near], row[far], "\(dots) dots, \(bands)")
                }
                XCTAssertEqual(row.max(), row[dots / 2], "\(dots) dots, \(bands)")
            }
        }
    }

    func testEvenCountSharesTheTopBetweenTheTwoMiddleDots() {
        let row = RickMarkState.centerOut(highHeavy, dots: 6)
        XCTAssertEqual(row[2], row[3])
        XCTAssertGreaterThan(row[2], row[1])
        XCTAssertGreaterThan(row[1], row[0])
    }

    func testOddCountGivesTheSingleMiddleDotTheTop() {
        let row = RickMarkState.centerOut(highHeavy, dots: 5)
        XCTAssertGreaterThan(row[2], row[1])
        XCTAssertGreaterThan(row[1], row[0])
    }

    func testLoudnessNotPitchSetsTheMiddle() {
        XCTAssertEqual(RickMarkState.centerOut(lowHeavy, dots: 6)[2], RickMarkState.centerOut(highHeavy, dots: 6)[2], accuracy: 1e-6)
    }

    func testLouderVoiceLiftsEveryDot() {
        let quiet = RickMarkState.centerOut(lowHeavy.map { $0 * 0.4 }, dots: 6)
        let loud = RickMarkState.centerOut(lowHeavy, dots: 6)
        for dot in 0 ..< 6 { XCTAssertGreaterThan(loud[dot], quiet[dot]) }
    }

    func testSilenceAndNoBandsStayFlat() {
        XCTAssertEqual(RickMarkState.centerOut([Float](repeating: 0, count: 8), dots: 6), [Float](repeating: 0, count: 6))
        XCTAssertEqual(RickMarkState.centerOut([], dots: 6), [Float](repeating: 0, count: 6))
    }

    func testLevelsStayInRange() {
        XCTAssertEqual(RickMarkState.centerOut([2, 2], dots: 5).max(), 1)
        XCTAssertEqual(RickMarkState.centerOut([-1, -1], dots: 4), [0, 0, 0, 0])
    }

    func testFewerBandsThanGroupsStillFallsOff() {
        let row = RickMarkState.centerOut([0.5], dots: 6)
        XCTAssertEqual(row[2], 0.5, accuracy: 1e-6)
        XCTAssertGreaterThan(row[2], row[0])
    }
}
