import XCTest
@testable import KeySwitch

final class TapRecoveryTests: XCTestCase {
    func testRestartsAfterAPauseAndBacksOff() {
        var recovery = TapRecovery()
        XCTAssertFalse(recovery.shouldRestart(now: 0, running: true, userPaused: false))
        XCTAssertFalse(recovery.shouldRestart(now: 1, running: false, userPaused: false))
        XCTAssertFalse(recovery.shouldRestart(now: 5, running: false, userPaused: false))
        XCTAssertTrue(recovery.shouldRestart(now: 6, running: false, userPaused: false))
        // It ran for a moment and stopped again: wait longer.
        XCTAssertFalse(recovery.shouldRestart(now: 7, running: true, userPaused: false))
        XCTAssertFalse(recovery.shouldRestart(now: 8, running: false, userPaused: false))
        XCTAssertFalse(recovery.shouldRestart(now: 14, running: false, userPaused: false))
        XCTAssertTrue(recovery.shouldRestart(now: 18, running: false, userPaused: false))
        // Healthy for two minutes: back to the short pause.
        XCTAssertFalse(recovery.shouldRestart(now: 20, running: true, userPaused: false))
        XCTAssertFalse(recovery.shouldRestart(now: 140, running: true, userPaused: false))
        XCTAssertFalse(recovery.shouldRestart(now: 141, running: false, userPaused: false))
        XCTAssertTrue(recovery.shouldRestart(now: 146, running: false, userPaused: false))
    }

    func testDelayIsCappedAndMenuPauseIsRespected() {
        var recovery = TapRecovery()
        var now: TimeInterval = 0
        var restarts: [TimeInterval] = []
        while now < 3_000 {
            if recovery.shouldRestart(now: now, running: false, userPaused: false) { restarts.append(now) }
            now += 1
        }
        XCTAssertEqual(restarts[1] - restarts[0], 10)
        XCTAssertEqual(restarts[restarts.count - 1] - restarts[restarts.count - 2], TapRecovery.maxDelay)
        for t in 0..<1_000 {
            XCTAssertFalse(recovery.shouldRestart(now: 3_000 + Double(t), running: false, userPaused: true))
        }
    }
}
