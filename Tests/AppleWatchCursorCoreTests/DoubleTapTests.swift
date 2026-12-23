import XCTest
@testable import AppleWatchCursorCore

/// Synthetic taps shaped like recorded ones: a press and a softer release 0.24 s later.
private struct Hand {
    var time = 0.0
    typealias Hit = (at: Double,peak: Double)
    static func tap(_ at: Double = 0.02,peak: Double = 0.35) -> [Hit] { [(at,peak),(at+0.24,peak*0.8)] }
    static func pair(_ gap: Double,peak: Double = 0.35) -> [Hit] { tap(peak: peak)+tap(0.02+gap,peak: peak) }
    mutating func samples(_ seconds: Double,_ hits: [Hit] = [],turning: ((Double) -> Double)? = nil) -> [MotionSample] {
        (0..<Int((seconds*100).rounded())).map { i in
            time += 0.01
            let t = Double(i)/100
            let pulse = hits.reduce(0.0) { sum,h in t >= h.at && t < h.at+0.06 ? sum+h.peak*sin((t-h.at+0.01)/0.07 * .pi) : sum }
            return .init(time: time,acceleration: .init(0.05,0.004*sin(time*173),-1+pulse),rotation: .init(turning?(t) ?? 0.05,0,0),yaw: 0,pitch: 0)
        }
    }
    mutating func feed(_ s: inout GuidedTapSession,_ seconds: Double,_ hits: [Hit] = []) -> [TapProgress] { samples(seconds,hits).compactMap { s.process($0) } }
    mutating func feed(_ i: inout TapInterpreter,_ seconds: Double,_ hits: [Hit] = [],turning: ((Double) -> Double)? = nil) -> [TapInterpreter.Event] {
        samples(seconds,hits,turning: turning).flatMap { i.process($0) }
    }
    /// Setup up to the point where double taps are asked for.
    mutating func singles() -> GuidedTapSession {
        var s = GuidedTapSession(); _ = feed(&s,2.2)
        for _ in 0..<7 { _ = feed(&s,1.5,Self.tap()) }
        return s
    }
    mutating func learned(gap: Double) -> TapCalibration? {
        var s = singles(); for _ in 0..<4 { _ = feed(&s,2.2+gap,Self.pair(gap)) }
        return s.calibration
    }
}
private func actions(_ events: [TapInterpreter.Event]) -> [TapGestureRecognizer.Action] { events.compactMap { if case .action(let a) = $0 { return a }; return nil } }
private func notes(_ events: [TapInterpreter.Event]) -> [String] { events.compactMap { if case .note(let n,_) = $0 { return n }; return nil } }

final class DoubleTapLearningTests: XCTestCase {
    func testTapDuringHoldStillStartsThatStepAgain() {
        var hand = Hand(), s = GuidedTapSession()
        _ = hand.feed(&s,1)
        XCTAssertEqual(hand.feed(&s,1,Hand.tap()).first?.outcome,.tooEarly)
        XCTAssertFalse(s.hasPractised); XCTAssertEqual(s.progress.count,0)
        XCTAssertEqual(hand.feed(&s,2.2).last?.outcome,.tryOne)
        // The same needed strength as after a calm start: a gentle tap is still enough.
        XCTAssertEqual(hand.feed(&s,1.5,Hand.tap(peak: 0.12)).first?.outcome,.practiced)
    }
    func testMovementDuringHoldStillStartsThatStepAgain() {
        var hand = Hand(), s = GuidedTapSession(); _ = hand.feed(&s,1)
        XCTAssertEqual(hand.samples(0.5,turning: { _ in 1.5 }).compactMap { s.process($0) }.first?.outcome,.moved)
        XCTAssertTrue(hand.feed(&s,1.3).isEmpty,"A full still period is needed again")
        XCTAssertEqual(hand.feed(&s,1).last?.outcome,.tryOne)
    }
    func testFourPairsAreCountedOneByOneAndSaved() throws {
        var hand = Hand(), s = hand.singles()
        XCTAssertEqual(s.progress.outcome,.doubleReady); XCTAssertEqual(s.progress.goal,4)
        for i in 1...4 {
            XCTAssertNil(s.calibration)
            let news = hand.feed(&s,2.5,Hand.pair(0.35))
            XCTAssertEqual(news.last?.outcome,i == 4 ? .done : .doubleGood); XCTAssertEqual(news.last?.count,i); XCTAssertTrue(news.last?.isGood ?? false)
        }
        let c = try XCTUnwrap(s.calibration), rule = try XCTUnwrap(c.double)
        XCTAssertTrue(c.isValid); XCTAssertEqual(rule.typicalGap,0.35,accuracy: 0.06); XCTAssertLessThan(rule.singleHigh,rule.doubleLow)
    }
    func testOneTapSlowPairAndStillnessAreExplainedAndNotCounted() {
        var hand = Hand(), s = hand.singles()
        XCTAssertEqual(hand.feed(&s,2,Hand.tap()).last?.outcome,.doubleOne)
        XCTAssertEqual(hand.feed(&s,2.5,Hand.pair(0.4)).last?.count,1)
        XCTAssertEqual(hand.feed(&s,3,Hand.pair(1.0)).last?.outcome,.doubleSlow)
        XCTAssertEqual(hand.feed(&s,7).last?.outcome,.doubleWaiting)
        XCTAssertEqual(s.progress.count,1); XCTAssertNil(s.calibration)
    }
    func testPairsThatLookLikeSinglesAreNeverSaved() {
        var hand = Hand(), s = hand.singles(), last: TapProgress?
        for _ in 0..<6 { last = hand.feed(&s,2.2,Hand.pair(0.02)).last }
        XCTAssertEqual(last?.outcome,.doubleUnclear); XCTAssertTrue(last?.advice.contains("bigger gap") ?? false)
        XCTAssertNil(s.calibration)
        // A slightly bigger gap then works, without starting over.
        for _ in 0..<4 { _ = hand.feed(&s,2.5,Hand.pair(0.35)) }
        XCTAssertNotNil(s.calibration?.double)
    }
    func testVeryQuickPairsAskForABiggerGapBecauseSinglesVaryBetweenDays() throws {
        let quick = Array(repeating: TapBurst.Shape(late: 0.33,peak: 0.4,rotation: 1,moved: false),count: 4)
        XCTAssertNil(DoubleTapRule(singles: [0.05,0.1,0.15,0.17,0.18,0.22],singleLength: 0.22,doubles: quick,maxRotation: 2))
        // Saved by the first build that learned double taps, with an 18 ms margin.
        let json = #"{"version":1,"threshold":0.1,"profile":{"version":1,"sampleCount":6,"reference":{"peak":0.4,"energy":0.19,"duration":0.22,"rotation":1.1}},"double":{"singleTypical":0.18,"singleHigh":0.239,"doubleLow":0.257,"doubleHigh":0.711,"pairWindow":0.5,"typicalGap":0.18,"maxRotation":2.76}}"#
        let saved = try JSONDecoder().decode(TapCalibration.self,from: Data(json.utf8))
        XCTAssertTrue(saved.isValid,"Clicks keep working"); XCTAssertNotNil(saved.double); XCTAssertNil(saved.doubleRule,"Too thin to trust, so taps should be redone")
    }
    func testRuleNeedsClearSeparationAndClampsTheWindow() throws {
        func shapes(_ late: Double) -> [TapBurst.Shape] { Array(repeating: .init(late: late,peak: 0.3,rotation: 0.4,moved: false),count: 4) }
        let singles = [0.27,0.28,0.29,0.3,0.31,0.32]
        XCTAssertNil(DoubleTapRule(singles: singles,singleLength: 0.33,doubles: shapes(0.45),maxRotation: 1))
        XCTAssertNil(DoubleTapRule(singles: singles,singleLength: 0.33,doubles: Array(shapes(0.6).prefix(3)),maxRotation: 1))
        XCTAssertEqual(try XCTUnwrap(DoubleTapRule(singles: singles,singleLength: 0.33,doubles: shapes(0.5),maxRotation: 1)).pairWindow,0.5)
        XCTAssertEqual(try XCTUnwrap(DoubleTapRule(singles: singles,singleLength: 0.1,doubles: shapes(1.6),maxRotation: 1)).pairWindow,0.8)
        let rule = try XCTUnwrap(DoubleTapRule(singles: singles,singleLength: 0.33,doubles: shapes(0.6),maxRotation: 1))
        XCTAssertEqual(rule.verdict(late: 0.32,tapsMatched: 1),.single)
        XCTAssertEqual(rule.verdict(late: (rule.singleHigh+rule.doubleLow)/2,tapsMatched: 1),.ambiguous)
        XCTAssertEqual(rule.verdict(late: 0.6,tapsMatched: 0),.double)
        XCTAssertEqual(rule.verdict(late: 1.4,tapsMatched: 1),.ambiguous)
    }
}

final class TapInterpreterTests: XCTestCase {
    private func live(_ c: TapCalibration?,_ hand: inout Hand) -> TapInterpreter { var i = TapInterpreter(calibration: c); _ = hand.feed(&i,1); return i }

    func testNaturalPairsToggleAndSinglesClick() throws {
        for gap in [0.2,0.3,0.4,0.5,0.6,0.7,0.8] {
            var hand = Hand(); let c = try XCTUnwrap(hand.learned(gap: gap),"gap \(gap)")
            var i = live(c,&hand)
            for _ in 0..<3 {
                XCTAssertEqual(actions(hand.feed(&i,2.5+gap,Hand.pair(gap))),[.toggleControl],"gap \(gap)")
                XCTAssertEqual(actions(hand.feed(&i,2.5,Hand.tap())),[.singleClick],"gap \(gap)")
            }
        }
    }
    func testABurstIsNeverBothAClickAndASwitch() throws {
        var hand = Hand(); let c = try XCTUnwrap(hand.learned(gap: 0.35))
        for step in 0...75 {
            var i = live(c,&hand); let gap = Double(step)/100, found = actions(hand.feed(&i,3,Hand.pair(gap)))
            // Far enough apart, two taps are simply two clicks.
            XCTAssertTrue(found.count <= 1 || gap > 0.6 && found == [.singleClick,.singleClick],"gap \(gap): \(found)")
        }
    }
    func testAmbiguousBurstDoesNothing() throws {
        var hand = Hand(); let c = try XCTUnwrap(hand.learned(gap: 0.5)), rule = try XCTUnwrap(c.double)
        var i = live(c,&hand)
        // The last hit lands between this wearer's singles and doubles.
        let late = (rule.singleHigh+rule.doubleLow)/2
        let events = hand.feed(&i,2.5,[(0.02,0.35),(0.02+late-0.02,0.3)])
        XCTAssertTrue(actions(events).isEmpty,"\(events)"); XCTAssertTrue(notes(events).contains("tap.ambiguous"),"\(events)")
        XCTAssertEqual(actions(hand.feed(&i,2.5,Hand.tap())),[.singleClick],"The next tap works again")
    }
    func testClickThenMovingTheArmStillClicksAndNeverSwitches() throws {
        var hand = Hand(); let c = try XCTUnwrap(hand.learned(gap: 0.35)); var i = live(c,&hand)
        let events = hand.feed(&i,2.5,Hand.tap()+[(0.55,0.4)],turning: { $0 > 0.45 && $0 < 1 ? 2.5 : 0.05 })
        XCTAssertEqual(actions(events),[.singleClick])
    }
    func testShakeWhileTurningIsNeverADouble() throws {
        var hand = Hand(); let c = try XCTUnwrap(hand.learned(gap: 0.35)); var i = live(c,&hand)
        XCTAssertTrue(actions(hand.feed(&i,2.5,Hand.pair(0.35),turning: { $0 > 0.1 && $0 < 1 ? 2.5 : 0.05 })).filter { $0 == .toggleControl }.isEmpty)
    }
    func testThirdTapInCooldownDoesNothing() throws {
        var hand = Hand(); let c = try XCTUnwrap(hand.learned(gap: 0.3)); var i = live(c,&hand)
        let events = hand.feed(&i,3,Hand.pair(0.3)+Hand.tap(0.95))
        XCTAssertEqual(actions(events),[.toggleControl]); XCTAssertTrue(notes(events).contains("tap.ignored"),"\(events)")
    }
    func testClickTargetIsRememberedFromTheTapAndForgottenAfterwards() throws {
        var hand = Hand(); let c = try XCTUnwrap(hand.learned(gap: 0.35)); var i = live(c,&hand)
        _ = hand.feed(&i,0.45,Hand.tap()); XCTAssertNotNil(i.pendingSince)
        _ = hand.feed(&i,1.5); XCTAssertNil(i.pendingSince)
        _ = hand.feed(&i,0.45,Hand.tap()); i.cancelPending(); XCTAssertNil(i.pendingSince)
        XCTAssertTrue(actions(hand.feed(&i,1.5)).isEmpty,"A cancelled tap may not click later")
    }
    func testSuppressedAndRejectedTapsAreExplained() throws {
        var hand = Hand(); let c = try XCTUnwrap(hand.learned(gap: 0.35)); var i = live(c,&hand)
        i.suppress(until: hand.time+1)
        let quiet = hand.feed(&i,2,Hand.tap())
        XCTAssertTrue(actions(quiet).isEmpty)
        XCTAssertTrue(quiet.contains { if case .note("tap.ignored",let d) = $0 { return d.hasPrefix("suppressed") }; return false },"\(quiet)")
        // A rattle that goes on for longer than this wearer's double taps.
        let long = hand.feed(&i,2.5,(0..<26).map { (0.02+Double($0)*0.06,$0.isMultiple(of: 2) ? 0.3 : -0.3) })
        XCTAssertTrue(long.contains { if case .note("tap.rejected",let d) = $0 { return d.hasPrefix("tooLong") }; return false },"\(long)")
        XCTAssertTrue(actions(long).isEmpty,"\(long)")
    }

    // MARK: Calibrations saved by earlier versions

    private func old() throws -> TapCalibration {
        let json = #"{"version":1,"threshold":0.06,"profile":{"version":1,"sampleCount":6,"reference":{"peak":0.27,"energy":0.13,"duration":0.33,"rotation":0.7}}}"#
        return try JSONDecoder().decode(TapCalibration.self,from: Data(json.utf8))
    }
    func testOldCalibrationStillLoadsAndNewOneRoundTrips() throws {
        let saved = try old(); XCTAssertTrue(saved.isValid); XCTAssertNil(saved.double)
        var hand = Hand(); let new = try XCTUnwrap(hand.learned(gap: 0.35))
        let back = try JSONDecoder().decode(TapCalibration.self,from: JSONEncoder().encode(new))
        XCTAssertEqual(back.double,new.double); XCTAssertTrue(back.isValid)
    }
    func testOldCalibrationBehavesExactlyAsBefore() throws {
        var hand = Hand(); let learned = try XCTUnwrap(hand.learned(gap: 0.35)), saved = TapCalibration(threshold: learned.threshold,profile: learned.profile)
        var seen: [TapGestureRecognizer.Action] = []
        var now = TapInterpreter(calibration: saved), detector = TapDetector(), gestures = TapGestureRecognizer()
        detector.threshold = saved.threshold; detector.refractoryPeriod = 0.12
        var stream = hand.samples(1)
        for gap in stride(from: 0.1,through: 1.2,by: 0.05) { stream += hand.samples(3,Hand.pair(gap))+hand.samples(2,Hand.tap(peak: gap*0.4)) }
        for s in stream {
            var expected: [TapGestureRecognizer.Action?] = []
            switch detector.process(s) {
            case .began?: gestures.began(time: s.time)
            case .candidate(let x)?: expected.append(saved.profile.matches(x) ? gestures.recognized(time: s.time) : gestures.rejected(time: s.time))
            case .rejected?: expected.append(gestures.rejected(time: s.time))
            case nil: break
            }
            expected.append(gestures.poll(time: s.time))
            let got = actions(now.process(s)); XCTAssertEqual(got,expected.compactMap { $0 }); seen += got
        }
        XCTAssertTrue(seen.contains(.toggleControl)); XCTAssertTrue(seen.contains(.singleClick))
    }
}
