import XCTest
@testable import AppleWatchCursorCore

private let radians = Double.pi/180

/// Simulates a forearm. x = twist along the forearm, y = tilt, z = turn about gravity.
private struct Arm {
    var time = 0.0
    var right = 0.0, up = 0.0, twist = 0.0
    var heading = 0.0          // Which way the person happens to face, in degrees.
    var base = Quaternion.fromRotationVector(.init(0.35,0.15,0)) // Natural forearm tilt and roll.
    var handSign = 1.0         // +1 left wrist, -1 right wrist.
    var jitter = 0.0           // Peak wobble in degrees.
    var rate = 33.0
    private var n = 0.0
    init() {}
    var pose: Quaternion {
        let wobble = Vector3(sin(n*2.1),sin(n*1.7+1),sin(n*2.9+2))*(jitter*radians/sqrt(3))
        let motion = Vector3(twist*radians,-up*handSign*radians,-right*radians)+wobble
        // The forearm faces +x before the person turns, so the motion axes are the level frame's.
        return Quaternion.fromRotationVector(.init(0,0,heading*radians))*Quaternion.fromRotationVector(motion)*level
    }
    /// `base` turned so the forearm heading is exactly zero.
    private var level: Quaternion { Quaternion.fromRotationVector(.init(0,0,-base.forearmHeading))*base }
    mutating func step() { time += 1/rate; n += 1 }
}

private extension PointingSession {
    @discardableResult
    mutating func hold(_ arm: inout Arm,_ seconds: Double) -> [Event] {
        var events: [Event] = []
        for _ in 0..<Int(seconds*arm.rate) { arm.step(); if let e = process(time: arm.time,pose: arm.pose) { events.append(e) } }
        return events
    }
    @discardableResult
    mutating func move(_ arm: inout Arm,right: Double,up: Double,twist: Double = 0,seconds: Double = 0.7) -> [Event] {
        let r = arm.right, u = arm.up, t = arm.twist, count = Int(seconds*arm.rate)
        var events: [Event] = []
        for i in 1...count {
            let s = (1-cos(Double(i)/Double(count) * .pi))/2
            arm.right = r+(right-r)*s; arm.up = u+(up-u)*s; arm.twist = t+(twist-t)*s; arm.step()
            if let e = process(time: arm.time,pose: arm.pose) { events.append(e) }
        }
        return events
    }
    /// Out from wherever the arm is and back again.
    mutating func swing(_ arm: inout Arm,right: Double = 0,up: Double = 0) -> [Event] {
        let r = arm.right, u = arm.up
        return move(&arm,right: r+right,up: u+up)+move(&arm,right: r,up: u)
    }
}

final class ArmAnglesTests: XCTestCase {
    func testKnownRotationsReadAsTheSameDegrees() throws {
        for degrees in [1.0,20,45,90] {
            let turned = Quaternion.fromRotationVector(.init(0,0,-degrees*radians))
            let a = try XCTUnwrap(ArmAngles(rest: .identity,current: turned))
            XCTAssertEqual(a.total,degrees,accuracy: 0.0001); XCTAssertEqual(a.right,degrees,accuracy: 0.0001)
            XCTAssertEqual(a.up,0,accuracy: 0.0001)
        }
    }
    func testLeftAndRightWristNameTheSameTiltOppositely() throws {
        // x axis tips toward the floor: that lowers the hand on the left wrist, the elbow on the right.
        let tipped = Quaternion.fromRotationVector(.init(0,30*radians,0))
        XCTAssertLessThan(tipped.rotate(.init(1,0,0)).z,0)
        XCTAssertEqual(try XCTUnwrap(ArmAngles(rest: .identity,current: tipped,wrist: .init(isRight: false))).up,-30,accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(ArmAngles(rest: .identity,current: tipped,wrist: .init(isRight: true))).up,30,accuracy: 0.0001)
        let unknown = try XCTUnwrap(ArmAngles(rest: .identity,current: tipped,wrist: .init(crownOnLeft: true)))
        XCTAssertFalse(unknown.upIsSigned); XCTAssertEqual(unknown.along(.down),30,accuracy: 0.0001)
    }
    func testDiagonalMovementKeepsTrueTotalAndDirection() throws {
        var arm = Arm(); let rest = arm.pose
        arm.right = 24; arm.up = -18
        let a = try XCTUnwrap(ArmAngles(rest: rest,current: arm.pose))
        XCTAssertEqual(a.total,30,accuracy: 0.001)   // 3-4-5: not aligned to either axis.
        XCTAssertEqual(a.right,24,accuracy: 0.001); XCTAssertEqual(a.up,-18,accuracy: 0.001)
        XCTAssertEqual(hypot(a.gauge.x,a.gauge.y),30,accuracy: 0.001)
        XCTAssertGreaterThan(a.gauge.x,0); XCTAssertGreaterThan(a.gauge.y,0) // Right and down on screen.
    }
    func testDisplayedTotalMatchesCalibrationDistanceInAnyPoseAndHeading() throws {
        for i in 0..<60 {
            var arm = Arm(); arm.heading = Double(i)*37
            arm.base = .fromRotationVector(.init(sin(Double(i)),cos(Double(i))*0.6,0.3))
            let rest = arm.pose; arm.right = Double(i%7)*6-18; arm.up = Double(i%5)*8-16; arm.twist = Double(i%3)*5
            let now = arm.pose, a = try XCTUnwrap(ArmAngles(rest: rest,current: now))
            XCTAssertEqual(a.total,try XCTUnwrap(rest.distance(to: now))/radians,accuracy: 0.0001)
            XCTAssertEqual(a.right,arm.right,accuracy: 0.01); XCTAssertEqual(a.up,arm.up,accuracy: 0.01)
            XCTAssertEqual(a.twist,arm.twist,accuracy: 0.01)
        }
    }
}

final class PointingSessionTests: XCTestCase {
    private func finish(_ session: inout PointingSession,_ arm: inout Arm,down: Double = -30,right: Double = 28) -> OrientationCalibrationProfile? {
        session.hold(&arm,1.2); _ = session.swing(&arm,up: down); session.hold(&arm,1.8)
        let events = session.swing(&arm,right: right)+session.hold(&arm,0.5)
        for case .finished(let profile) in events { return profile }
        return nil
    }
    func testTwoSwingsFinishQuicklyAndMapCorrectlyOnEitherWrist() throws {
        for sign in [1.0,-1.0] {
            var arm = Arm(); arm.handSign = sign; arm.heading = 130
            var session = PointingSession(wrist: .init(isRight: sign < 0))
            let profile = try XCTUnwrap(finish(&session,&arm))
            XCTAssertLessThan(arm.time,8)
            XCTAssertEqual(try XCTUnwrap(session.results[.down]).degrees,30,accuracy: 1)
            XCTAssertEqual(try XCTUnwrap(session.results[.right]).degrees,28,accuracy: 1)
            let rest = arm.pose
            arm.right = 14; let r = try XCTUnwrap(profile.offset(from: rest,to: arm.pose))
            XCTAssertEqual(r.x,0.5,accuracy: 0.05); XCTAssertEqual(r.y,0,accuracy: 0.05)
            arm.right = 0; arm.up = 15; let u = try XCTUnwrap(profile.offset(from: rest,to: arm.pose))
            XCTAssertEqual(u.y,-0.5,accuracy: 0.05); XCTAssertEqual(u.x,0,accuracy: 0.05)
        }
    }
    /// The reported failure: an 18 degree first sweep, then a start about 15 degrees off,
    /// with the display dimming mid-hold. The old detector waited for ever in silence.
    func testReportedFailureNowFinishes() throws {
        var old = OrientationSweepDetector(expectedStart: .fromRotationVector(.init(18.4*radians,0,0)),tolerance: 18.4*radians*0.25)
        for i in 0..<1500 { XCTAssertNil(old.process(time: Double(i)/33,pose: .fromRotationVector(.init(3.4*radians,0,0)))) }

        var arm = Arm(), session = PointingSession()
        session.hold(&arm,1.2)
        // The same small sweep is simply accepted; an even smaller one says what was measured.
        let short = session.swing(&arm,up: -12)
        XCTAssertTrue(short.contains { if case .retry(let why) = $0 { return why.contains("12°") && why.contains("15°") }; return false },"\(short)")
        // Next try starts 15 degrees away from where the last one ended.
        session.move(&arm,right: 11,up: 10); session.hold(&arm,1.2)
        XCTAssertTrue(session.swing(&arm,up: -18.4).contains { if case .accepted = $0 { return true }; return false })
        XCTAssertEqual(session.step,.right)
        // Display sleeps mid-hold for four seconds.
        session.hold(&arm,0.9); arm.time += 4
        XCTAssertEqual(session.hold(&arm,0.1),[.interrupted])
        XCTAssertNotNil(session.results[.down],"A finished swing survives a dropout")
        XCTAssertTrue(session.hold(&arm,1).contains(.go))
        XCTAssertTrue(session.swing(&arm,right: 30).contains { if case .finished = $0 { return true }; return false })
    }
    func testDropoutMidSwingNeverJoinsOldAndNewPoses() {
        var arm = Arm(), session = PointingSession()
        session.hold(&arm,1.2); session.move(&arm,right: 0,up: -12,seconds: 0.3)
        arm.time += 1; arm.up = -40
        XCTAssertEqual(session.hold(&arm,0.1),[.interrupted])
        XCTAssertTrue(session.results.isEmpty); XCTAssertEqual(session.detector.stage,.resting)
    }
    func testShortBluetoothHiccupDoesNotRestartTheHold() {
        var arm = Arm(), session = PointingSession()
        session.hold(&arm,0.5); arm.time += 0.3
        XCTAssertFalse(session.hold(&arm,1).contains(.interrupted))
        XCTAssertEqual(session.detector.stage,.ready)
    }
    func testJitteryHandIsToldWhyThenAccepted() {
        var arm = Arm(), session = PointingSession(); arm.jitter = 4.2
        session.hold(&arm,2.9)
        XCTAssertEqual(session.detector.stage,.resting); XCTAssertGreaterThan(session.detector.wobble,1.2)
        XCTAssertTrue(session.guidance.contains("shaky"),session.guidance)
        XCTAssertTrue(session.hold(&arm,4).contains(.go))
        XCTAssertTrue(session.swing(&arm,up: -30).contains { if case .accepted = $0 { return true }; return false })
        session.hold(&arm,8)
        XCTAssertTrue(session.swing(&arm,right: 30).contains { if case .finished = $0 { return true }; return false })
    }
    func testTwoShortSwingsLowerTheTarget() {
        var arm = Arm(), session = PointingSession()
        for _ in 0..<2 { session.hold(&arm,1.6); XCTAssertFalse(session.swing(&arm,up: -12).isEmpty) }
        XCTAssertEqual(session.detector.target,PointingSession.easyTarget)
        session.hold(&arm,1.6)
        XCTAssertTrue(session.swing(&arm,up: -12).contains { if case .accepted = $0 { return true }; return false })
    }
    /// Seen on a real arm: people wind up the opposite way before the swing.
    func testWindUpIsIgnoredAndTheRealDirectionIsLearned() throws {
        for sign in [1.0,-1.0] {
            var arm = Arm(); arm.handSign = sign
            var session = PointingSession(wrist: .init(isRight: sign < 0))
            session.hold(&arm,1.2); session.move(&arm,right: 0,up: 30)
            XCTAssertTrue(session.guidance.contains("That's up"),session.guidance)
            XCTAssertTrue((session.move(&arm,right: 0,up: -30)+session.move(&arm,right: 0,up: 0)).contains { if case .accepted = $0 { return true }; return false })
            session.hold(&arm,1.8); session.move(&arm,right: -35,up: 0)
            let events = session.move(&arm,right: 28,up: 0)+session.move(&arm,right: 0,up: 0)
            let profile = try XCTUnwrap(events.compactMap { if case .finished(let p) = $0 { return p }; return nil }.first,"\(events)")
            let rest = arm.pose; arm.right = 14; arm.up = -15
            let o = try XCTUnwrap(profile.offset(from: rest,to: arm.pose))
            XCTAssertEqual(o.x,0.5,accuracy: 0.06); XCTAssertEqual(o.y,0.5,accuracy: 0.06)
        }
    }
    func testOppositeSwingAloneIsNeverLearnedHoweverOften() {
        var arm = Arm(), session = PointingSession()
        for _ in 0..<5 { session.hold(&arm,1.4); _ = session.swing(&arm,up: 30) }
        XCTAssertTrue(session.results.isEmpty)
        session.hold(&arm,1.4)
        XCTAssertTrue(session.swing(&arm,up: -30).contains { if case .accepted = $0 { return true }; return false })
    }
    func testPausingAtTheFarSideFirstMeasuresFromThere() throws {
        var arm = Arm(), session = PointingSession()
        session.hold(&arm,1.2); session.move(&arm,right: 0,up: 25); session.hold(&arm,1.5)
        XCTAssertEqual(session.detector.stage,.ready); XCTAssertEqual(session.detector.angles.total,0,accuracy: 0.5)
        session.move(&arm,right: 0,up: -10); session.move(&arm,right: 0,up: 20)
        XCTAssertEqual(try XCTUnwrap(session.results[.down]).degrees,35,accuracy: 1.5)
    }
    func testTwistIsExplainedOnceThenRespected() {
        var arm = Arm(), session = PointingSession()
        session.hold(&arm,1.2)
        let first = session.move(&arm,right: 0,up: -5,twist: 40)+session.move(&arm,right: 0,up: 0)
        XCTAssertTrue(first.contains { if case .retry(let why) = $0 { return why.contains("twist") }; return false },"\(first)")
        session.hold(&arm,1.6)
        XCTAssertTrue((session.move(&arm,right: 0,up: -5,twist: 40)+session.move(&arm,right: 0,up: 0)).contains { if case .accepted = $0 { return true }; return false })
    }
    /// 100-130% of the target in the wrong direction used to be told to go further, "to 15°".
    func testLongEnoughButSidewaysGetsDirectionAdviceAndKeepsTheTarget() {
        for (right,twist) in [(17.0,0.0),(0,17)] {
            var arm = Arm(), session = PointingSession()
            session.hold(&arm,1.2)
            var events = session.move(&arm,right: right,up: -2,twist: twist)
            XCTAssertTrue(session.detector.isOffCourse); XCTAssertTrue(session.guidance.contains("straight down"),session.guidance)
            events += session.move(&arm,right: 0,up: 0)
            let advice = events.compactMap { if case .retry(let why) = $0 { return why }; return nil }
            XCTAssertEqual(advice.count,1); XCTAssertTrue(advice[0].contains(twist > 0 ? "twist" : "didn't go down"),"\(advice)")
            // It was not a short try, so one real short swing doesn't lower the target yet.
            session.hold(&arm,1.6); _ = session.swing(&arm,up: -12)
            XCTAssertEqual(session.detector.target,PointingSession.normalTarget)
        }
    }
    func testGoodSwingIsNeverCalledOffCourse() {
        var arm = Arm(), session = PointingSession(); session.hold(&arm,1.2)
        session.move(&arm,right: 6,up: -14); XCTAssertFalse(session.detector.isOffCourse)
        XCTAssertEqual(session.detector.stage,.returning)
    }
    func testHugeSwingIsNotSaved() {
        var arm = Arm(), session = PointingSession()
        session.hold(&arm,1.2); _ = session.swing(&arm,up: -30); session.hold(&arm,1.8)
        XCTAssertTrue(session.swing(&arm,right: 159).contains { if case .retry(let why) = $0 { return why.contains("much more than needed") }; return false })
        XCTAssertNil(session.results[.right])
    }
    func testParallelSwingIsExplainedAndKeepsTheFirst() {
        var arm = Arm(), session = PointingSession()
        session.hold(&arm,1.2); _ = session.swing(&arm,up: -30); session.hold(&arm,1.8)
        XCTAssertTrue(session.swing(&arm,right: 6,up: -30).contains { if case .retry(let why) = $0 { return why.contains("didn't go right") }; return false })
        session.hold(&arm,1.6)
        let events = session.swing(&arm,right: 6,up: -30)
        XCTAssertTrue(events.contains { if case .retry(let why) = $0 { return why.contains("apart") }; return false },"\(events)")
        XCTAssertNotNil(session.results[.down]); XCTAssertEqual(session.step,.right)
    }
    func testHoldingAtTheEndAlsoCounts() {
        var arm = Arm(), session = PointingSession()
        session.hold(&arm,1.2); session.move(&arm,right: 0,up: -30)
        XCTAssertTrue(session.hold(&arm,2.2).contains { if case .accepted = $0 { return true }; return false })
    }
    func testStillnessAndSlowDriftNeverCount() {
        var arm = Arm(), session = PointingSession(); arm.jitter = 0.5
        session.hold(&arm,5); session.move(&arm,right: 6,up: 0,seconds: 5); session.hold(&arm,3)
        XCTAssertTrue(session.results.isEmpty); XCTAssertEqual(session.detector.stage,.ready)
    }
    func testAttemptChangesForEveryRestartAndRedoKeepsTheOther() throws {
        var arm = Arm(), session = PointingSession()
        XCTAssertNotNil(finish(&session,&arm)); XCTAssertTrue(session.isFinished)
        let attempt = session.attempt; session.redo(.down)
        XCTAssertNotEqual(session.attempt,attempt); XCTAssertNil(session.results[.down]); XCTAssertNotNil(session.results[.right])
        session.hold(&arm,1.2)
        XCTAssertTrue(session.swing(&arm,up: -26).contains { if case .finished = $0 { return true }; return false })
        session.startOver(); XCTAssertTrue(session.results.isEmpty); XCTAssertEqual(session.step,.down)
    }
    func testMappingIgnoresTheWayThePersonFacesAfterASensorRestart() throws {
        var arm = Arm(), session = PointingSession()
        let profile = try XCTUnwrap(finish(&session,&arm))
        for heading in stride(from: 0.0,to: 360,by: 45) {
            arm.heading = heading; arm.right = 0; arm.up = 0; let rest = arm.pose
            arm.up = -15
            let o = try XCTUnwrap(profile.offset(from: rest,to: arm.pose))
            XCTAssertEqual(o.x,0,accuracy: 0.05,"\(heading)"); XCTAssertEqual(o.y,0.5,accuracy: 0.05,"\(heading)")
        }
    }
    func testReachIsLimitedSoSmallSwingsAreNotTwitchy() throws {
        func swing(_ d: SwingDirection,_ v: Vector3) -> Swing { .init(direction: d,vector: v,duration: 1) }
        let p = try OrientationCalibrationProfile.train(down: swing(.down,.init(0,60*radians,0)),right: swing(.right,.init(0,0,-9*radians)))
        XCTAssertEqual(p.map(.init(0,35*radians,0)).y,1,accuracy: 0.001)
        XCTAssertEqual(p.map(.init(0,0,-9*radians)).x,0.5,accuracy: 0.001)
        XCTAssertThrowsError(try OrientationCalibrationProfile.train(down: swing(.down,.init(0,0.5,0)),right: swing(.right,.init(0,0.5,0.05))))
    }
    func testProfileSavedByOlderVersionKeepsItsMapping() throws {
        let json = #"{"horizontal":{"x":1,"y":0,"z":2},"vertical":{"x":0,"y":3,"z":0}}"#
        let old = try JSONDecoder().decode(OrientationCalibrationProfile.self,from: Data(json.utf8))
        XCTAssertNil(old.leveled); XCTAssertTrue(old.isValid)
        let a = Quaternion.fromRotationVector(.init(0.2,0.1,0.9)), b = Quaternion.fromRotationVector(.init(0.1,0.1,0.2))*a
        XCTAssertEqual(old.offset(from: a,to: b),old.map(try XCTUnwrap(a.rotation(to: b))))
    }
    func testSignalMeterStates() {
        var meter = SignalMeter(); XCTAssertEqual(meter.state(now: 1),.asleep)
        for i in 0..<66 { meter.frame(at: Double(i)/33) }
        XCTAssertEqual(meter.state(now: 2),.live); XCTAssertEqual(meter.rate(now: 2),33,accuracy: 1)
        XCTAssertEqual(meter.state(now: 2.6),.patchy); XCTAssertEqual(meter.state(now: 3.5),.asleep)
        meter.reset(); for i in 0..<16 { meter.frame(at: Double(i)/8) }
        XCTAssertEqual(meter.state(now: 1.9),.patchy)
    }
}

final class GuidedTapSessionTests: XCTestCase {
    private var time = 0.0
    override func setUp() { time = 0 }
    private func run(_ session: inout GuidedTapSession,_ seconds: Double,peak: Double = 0,noise: Double = 0.004,rotation: Double = 0.05) -> [TapProgress] {
        var out: [TapProgress] = []
        for i in 0..<Int(seconds*100) {
            time += 0.01
            let pulse = i < 5 ? peak*sin(Double(i+1)/6 * .pi) : 0
            let hum = noise*sin(time*173)
            if let p = session.process(.init(time: time,acceleration: .init(0.05,hum,-1+pulse),rotation: .init(rotation,0,0),yaw: 0,pitch: 0)) { out.append(p) }
        }
        return out
    }
    func testPracticeThenSixTapsAtOwnPaceLearns() throws {
        var s = GuidedTapSession()
        XCTAssertEqual(run(&s,2.2).last?.outcome,.tryOne)
        XCTAssertEqual(run(&s,1.3,peak: 0.35).map(\.outcome),[.practiced])
        for i in 1...6 {
            let updates = run(&s,1+Double(i)*0.4,peak: 0.3+Double(i%3)*0.05)
            XCTAssertEqual(updates.first?.outcome,.accepted); XCTAssertEqual(updates.first?.count,i)
            XCTAssertGreaterThan(updates.first?.strength ?? 0,1)
            if i == 6 { XCTAssertEqual(updates.last?.outcome,.doubleReady); XCTAssertEqual(updates.last?.count,0) }
        }
        XCTAssertNil(s.calibration,"Nothing may replace the saved taps before double taps are learned"); XCTAssertTrue(s.isLearningDoubles)
    }
    func testWeakTapGetsAdviceAndGoodTapsAreKept() {
        var s = GuidedTapSession(); _ = run(&s,2.2); _ = run(&s,1.3,peak: 0.35)
        XCTAssertEqual(run(&s,1.3,peak: 0.35).first?.count,1)
        XCTAssertEqual(run(&s,1.3,peak: 0.35).first?.count,2)
        let soft = run(&s,1.5,peak: 0.052)
        XCTAssertEqual(soft.first?.outcome,.tooSoft,"\(soft)"); XCTAssertEqual(soft.first?.count,2)
        XCTAssertLessThan(soft.first?.strength ?? 9,1)
        XCTAssertEqual(run(&s,1.3,peak: 0.35).first?.count,3)
    }
    func testDropoutKeepsTaps() {
        var s = GuidedTapSession(); _ = run(&s,2.2); _ = run(&s,1.3,peak: 0.35); _ = run(&s,1.3,peak: 0.35)
        time += 5; _ = run(&s,1.5)
        XCTAssertEqual(run(&s,1.3,peak: 0.35).first?.count,2)
    }
    func testStillnessOnlyEverAsksForATap() {
        var s = GuidedTapSession(); let updates = run(&s,20)
        XCTAssertNil(s.calibration); XCTAssertTrue(updates.dropFirst(2).allSatisfy { $0.outcome == .waiting && $0.count == 0 })
    }
    func testArmMovementIsNotCountedAsTaps() {
        var s = GuidedTapSession(); _ = run(&s,2.2)
        for _ in 0..<10 { _ = run(&s,1,peak: 0.3,rotation: 2.5) }
        XCTAssertEqual(s.progress.count,0); XCTAssertFalse(s.hasPractised); XCTAssertNil(s.calibration)
    }
    func testDifferentMovementsAreReplacedNotLearned() {
        var s = GuidedTapSession(); _ = run(&s,2.2); _ = run(&s,1.3,peak: 0.3)
        for i in 0..<6 { _ = run(&s,1.3,peak: i.isMultiple(of: 2) ? 0.09 : 1.2) }
        XCTAssertNil(s.calibration); XCTAssertEqual(s.progress.outcome,.uneven); XCTAssertLessThan(s.progress.count,6)
    }
    func testLearnedProfileIgnoresOrdinaryMovement() throws {
        func pair(_ s: inout GuidedTapSession) { _ = run(&s,0.5,peak: 0.35); _ = run(&s,1.6,peak: 0.35) }
        var s = GuidedTapSession(); _ = run(&s,2.2); for _ in 0..<7 { _ = run(&s,1.3,peak: 0.35) }
        for _ in 0..<4 { pair(&s) }
        let learned = try XCTUnwrap(s.calibration)
        var detector = TapDetector(); detector.threshold = learned.threshold; detector.refractoryPeriod = 0.12
        var clicks = 0
        for i in 0..<6000 {
            let t = Double(i)/100
            // Reaching, typing-sized shake and slow turns.
            let a = Vector3(0.12*sin(t*3),0.02*sin(t*19),-1+0.1*sin(t*5)), r = Vector3(0.9*sin(t*2),0.5*sin(t*3),0)
            if case .candidate(let x) = detector.process(.init(time: t,acceleration: a,rotation: r,yaw: 0,pitch: 0)), learned.profile.matches(x) { clicks += 1 }
        }
        XCTAssertEqual(clicks,0)
        var live = TapInterpreter(calibration: learned), actions = 0
        for i in 0..<6000 {
            let t = Double(i)/100
            let a = Vector3(0.12*sin(t*3),0.02*sin(t*19),-1+0.1*sin(t*5)), r = Vector3(0.9*sin(t*2),0.5*sin(t*3),0)
            for case .action in live.process(.init(time: t,acceleration: a,rotation: r,yaw: 0,pitch: 0)) { actions += 1 }
        }
        XCTAssertEqual(actions,0)
    }
}

final class GuideWireTests: XCTestCase {
    func testStatusWithGuideRoundTripsWithinTwentyBytes() throws {
        for step in [GuideState.Step.none,.taps,.down,.right,.tryIt,.between] {
            for phase in [GuideState.Phase.rest,.go,.back,.retry,.done] {
                let status = HostStatus(paired: true,session: 0xDEADBEEF,axisCalibrationRequest: 9,gesturesArmed: true,supportsOrientation: true,
                                        guide: .init(step: step,phase: phase,attempt: 255,target: 20))
                XCTAssertEqual(status.encode().count,10); XCTAssertEqual(HostStatus(data: status.encode()),status)
            }
        }
    }
    func testMalformedGuideIsRejected() {
        let good = Array(HostStatus(paired: true,session: 7,guide: .init(step: .down,phase: .go,attempt: 1,target: 20)).encode())
        for count in 0..<good.count { XCTAssertNil(HostStatus(data: Data(good.prefix(count))),"\(count)") }
        XCTAssertNil(HostStatus(data: Data(good+[0])))
        var bad = good; bad[7] = 0x06; XCTAssertNil(HostStatus(data: Data(bad)))
        bad = good; bad[7] = 0x91; XCTAssertNil(HostStatus(data: Data(bad)))
        bad = good; bad[9] = 91; XCTAssertNil(HostStatus(data: Data(bad)))
        bad = good; bad[1] |= 128; XCTAssertNil(HostStatus(data: Data(bad)))
        bad = good; bad[1] &= 63; XCTAssertNil(HostStatus(data: Data(bad)),"Extra bytes need the guide flag")
    }
    func testOlderAppsSeeExactlyTheOldFrames() throws {
        XCTAssertEqual(HostStatus(paired: true,session: 7).encode().count,6)
        XCTAssertEqual(HostStatus(paired: true,session: 7,axisCalibrationRequest: 3).encode().count,7)
        XCTAssertEqual(CommandFrame(kind: .hello,session: 7,sequence: 0).encode(),Data([2,1,7,0,0,0,0,0,0,0,0,0,0,0]))
        let hello = try XCTUnwrap(CommandFrame(data: try XCTUnwrap(CommandFrame(kind: .hello,session: 7,sequence: 0,guideVersion: 1).encode())))
        XCTAssertEqual(hello.guideVersion,1); XCTAssertEqual(hello.x,0)
        XCTAssertNil(CommandFrame(data: Data([2,1,7,0,0,0,0,0,0,0,0,1,0,0])))
    }
    func testReportsAndTapProgressRoundTripAndRejectJunk() throws {
        func wire(_ kind: CommandFrame.Kind,_ p: (x: Double,y: Double)) throws -> CommandFrame {
            let data = try XCTUnwrap(CommandFrame(kind: kind,session: 1,sequence: 1,x: p.x,y: p.y).encode())
            XCTAssertEqual(data.count,14); return try XCTUnwrap(CommandFrame(data: data))
        }
        for bits in 0..<64 {
            let report = WatchReport(wrist: .init(isRight: bits&1 != 0,crownOnLeft: bits&2 != 0),tapsReady: bits&4 != 0,staysAwake: bits&8 != 0,dimmed: bits&16 != 0,doubleReady: bits&32 != 0)
            XCTAssertEqual(WatchReport(try wire(.watchReport,report.payload)),report)
        }
        for raw in UInt8(0)...22 {
            for count in 0...6 {
                let p = TapProgress(outcome: try XCTUnwrap(.init(rawValue: raw)),count: count,strength: 1.5)
                let back = try XCTUnwrap(TapProgress(try wire(.tapProgress,p.payload)))
                XCTAssertEqual(back.outcome,p.outcome); XCTAssertEqual(back.count,count); XCTAssertEqual(back.strength,1.5,accuracy: 0.001)
                XCTAssertFalse(back.advice.isEmpty)
            }
        }
        XCTAssertNil(WatchReport(try wire(.watchReport,(64.0/255,0)))); XCTAssertNil(WatchReport(try wire(.watchReport,(-0.5,0))))
        XCTAssertNil(WatchReport(try wire(.watchReport,(0.5/255,0)))); XCTAssertNil(TapProgress(try wire(.tapProgress,(7.0/255,0))))
        XCTAssertNil(TapProgress(try wire(.tapProgress,(1,0)))); XCTAssertNil(TapProgress(try wire(.tapProgress,(0,-0.1))))
        XCTAssertNil(TapProgress(try wire(.watchReport,(0,0))))
        XCTAssertFalse(CommandFrame.Kind.tapProgress.isMovement)
    }
}

final class TargetPracticeTests: XCTestCase {
    func testRestingOnEachTargetFinishesAndPassingThroughDoesNot() throws {
        var practice = TargetPractice(), time = 0.0
        let first = TargetPractice.targets[0]
        practice.process(time: 0,offset: first); practice.process(time: 0.1,offset: .zero)
        XCTAssertEqual(practice.hits,0)
        // Two sightings either side of a gap are not a continuous rest.
        practice.process(time: 1,offset: first); practice.process(time: 3,offset: first)
        XCTAssertEqual(practice.hits,0)
        time = 4
        for target in TargetPractice.targets { for _ in 0..<20 { time += 0.033; practice.process(time: time,offset: target) } }
        XCTAssertEqual(practice.hits,4); XCTAssertNil(practice.current)
        XCTAssertGreaterThan(try XCTUnwrap(practice.seconds),4)
    }
    func testWatchCanAdoptAHoldTheMacAlreadyAccepted() {
        var detector = SwingDetector(direction: .right)
        for i in 0..<10 { _ = detector.process(time: Double(i)/60,pose: .identity) }
        XCTAssertEqual(detector.stage,.resting); detector.acceptHold(); XCTAssertEqual(detector.stage,.ready)
        _ = detector.process(time: 0.2,pose: .fromRotationVector(.init(0,0,-12*radians)))
        XCTAssertEqual(detector.angles.total,12,accuracy: 0.01)
    }
}
