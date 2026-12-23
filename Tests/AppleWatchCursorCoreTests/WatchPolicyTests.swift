import XCTest
@testable import AppleWatchCursorCore

final class CenteringGateTests: XCTestCase {
    /// Feeds 100 Hz rotation until the gate decides, and says when it did.
    private func run(deadline: Bool = true,seconds: Double = 10,_ rotation: (Double) -> Double) -> (CenteringGate.Event,Double)? {
        var gate = CenteringGate(start: 0,hasDeadline: deadline)
        for i in 0..<Int(seconds*100) {
            let t = Double(i)/100
            if let e = gate.process(time: t,rotation: rotation(t)) { return (e,t) }
        }
        return nil
    }
    func testRestingHandCentersQuickly() throws {
        let r = try XCTUnwrap(run { 0.05+0.05*abs(sin($0*9)) })
        XCTAssertEqual(r.0,.centered); XCTAssertLessThan(r.1,1.1)
    }
    func testOrdinaryUnsteadyHandStillCentersInTime() throws {
        let r = try XCTUnwrap(run { 0.22+0.1*sin($0*11) })
        XCTAssertEqual(r.0,.centered); XCTAssertLessThan(r.1,2)
    }
    func testMovingArmNeverCentersAndGivesUpInsideTheGracePeriod() throws {
        for speed in [0.36,0.6,1.5,6] {
            let r = try XCTUnwrap(run { _ in speed })
            XCTAssertEqual(r.0,.gaveUp,"\(speed)"); XCTAssertLessThan(r.1,2.7)
        }
        XCTAssertNil(run(deadline: false,seconds: 60) { _ in 0.6 },"Standby waits, and never accepts a moving arm")
        XCTAssertNil(run(deadline: false) { _ in .nan })
    }
    func testBriefTurnaroundIsNotStillness() throws {
        // A swinging arm is momentarily slow at each end.
        XCTAssertEqual(try XCTUnwrap(run { 2*abs(sin($0*5)) }).0,.gaveUp)
    }
    func testStillnessBeforeTheTapHasFadedDoesNotCount() throws {
        XCTAssertGreaterThan(try XCTUnwrap(run { _ in 0 }).1,CenteringGate.settle+CenteringGate.hold)
    }
}

final class StayAwakePolicyTests: XCTestCase {
    private let limited: [StayAwakePolicy.Use] = [.measuring,.setupPage,.standby]
    func testEverythingButALiveMouseEndsAfterTenIdleMinutes() {
        let p = StayAwakePolicy(now: 100)
        for use in limited {
            XCTAssertEqual(p.remaining(for: use,now: 100),600); XCTAssertEqual(p.remaining(for: use,now: 699),1)
            XCTAssertEqual(p.remaining(for: use,now: 700),0); XCTAssertEqual(p.remaining(for: use,now: 9999),0)
        }
        XCTAssertNil(p.remaining(for: .live,now: 9999)); XCTAssertEqual(p.remaining(for: .none,now: 100),0)
    }
    func testProgressExtendsAndNeverGoesBack() {
        var p = StayAwakePolicy(now: 0); p.progress(at: 500); p.progress(at: 20)
        XCTAssertEqual(p.remaining(for: .measuring,now: 1000),100)
    }
    func testWatchPauseEndsAnOpenSetupPageUntilSomethingIsStarted() {
        var p = StayAwakePolicy(now: 0); p.stopByWearer()
        XCTAssertEqual(p.remaining(for: .setupPage,now: 1),0)
        p.progress(at: 5) // Raising the wrist or the Mac changing page is not a new start.
        XCTAssertEqual(p.remaining(for: .setupPage,now: 5),0)
        p.start(at: 10); XCTAssertEqual(p.remaining(for: .setupPage,now: 10),600)
    }
    func testOnlyRealStepsAreProgress() {
        let go = GuideState(step: .down,phase: .go,attempt: 3,target: 15)
        XCTAssertFalse(GuideState(step: .down,phase: .retry,attempt: 4,target: 15).isProgress(since: go))
        XCTAssertFalse(GuideState(step: .down,phase: .rest,attempt: 4,target: 11).isProgress(since: go))
        XCTAssertTrue(GuideState(step: .down,phase: .back,attempt: 3,target: 15).isProgress(since: go))
        XCTAssertTrue(GuideState(step: .right,phase: .rest,attempt: 4,target: 15).isProgress(since: go))
        XCTAssertFalse(go.isProgress(since: go))
    }
}

final class TapRequestTests: XCTestCase {
    func testRelaunchedMacReusingAnAttemptNumberStillStartsTaps() {
        let first = GuideState(step: .taps,phase: .go,attempt: 1)
        XCTAssertTrue(first.startsTaps(after: GuideState(step: .between)))
        XCTAssertFalse(first.startsTaps(after: first),"A repeated status must not restart a round")
        XCTAssertTrue(GuideState(step: .taps,phase: .go,attempt: 2).startsTaps(after: first))
        XCTAssertTrue(first.startsTaps(after: nil),"After a reconnect the old state means nothing")
        XCTAssertFalse(GuideState(step: .between).startsTaps(after: first)); XCTAssertFalse(GuideState(step: .between).startsTaps(after: nil))
    }
    func testTooStrongIsNeverCalledStrongEnough() {
        let hard = TapProgress(outcome: .tooHard,count: 2,strength: 4)
        XCTAssertFalse(hard.isStrengthGood); XCTAssertEqual(hard.strengthText,"too strong")
        let good = TapProgress(outcome: .accepted,count: 2,strength: 1.4)
        XCTAssertTrue(good.isStrengthGood); XCTAssertEqual(good.strengthText,"strong enough ✓")
        XCTAssertEqual(TapProgress(outcome: .tooSoft,strength: 0.8).strengthText,"80% of the needed strength")
        XCTAssertEqual(TapProgress().strengthText,"none yet")
    }
}
