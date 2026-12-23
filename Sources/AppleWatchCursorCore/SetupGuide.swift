import Foundation

/// What the Mac wants the Watch to show during setup. Sent only to Watch apps that
/// announced support in their hello, so older apps keep receiving the frames they know.
public struct GuideState: Equatable, Sendable {
    public enum Step: UInt8, Sendable { case none, taps, down, right, tryIt
        /// Setup is open but between steps. Keeps the Watch sensing instead of ending its
        /// runtime session, which cannot be started again once the display is dimming.
        case between
    }
    public enum Phase: UInt8, Sendable { case rest, go, back, retry, done }
    public var step: Step
    public var phase: Phase
    /// Changes for every new attempt. The Watch restarts its local measurement then.
    public var attempt: UInt8
    public var target: UInt8
    public init(step: Step = .none,phase: Phase = .rest,attempt: UInt8 = 0,target: UInt8 = 0) {
        self.step = step; self.phase = phase; self.attempt = attempt; self.target = target
    }
    var bytes: [UInt8] { [step.rawValue | phase.rawValue << 4,attempt,target] }
    init?(bytes b: ArraySlice<UInt8>) {
        let b = Array(b)
        guard b.count == 3, let step = Step(rawValue: b[0] & 15), let phase = Phase(rawValue: b[0] >> 4), b[2] <= 90 else { return nil }
        self.init(step: step,phase: phase,attempt: b[1],target: b[2])
    }
    public var direction: SwingDirection? { step == .down ? .down : step == .right ? .right : nil }
}

/// Slow-changing facts about the Watch, packed into the ordinary 14-byte frame.
public struct WatchReport: Equatable, Sendable {
    public var wrist: WristSetup
    public var tapsReady: Bool
    /// The runtime session that keeps sensors going with a dimmed display is active.
    public var staysAwake: Bool
    public var dimmed: Bool
    /// The saved calibration also knows this wearer's double tap.
    public var doubleReady: Bool
    public init(wrist: WristSetup = .init(),tapsReady: Bool = false,staysAwake: Bool = false,dimmed: Bool = false,doubleReady: Bool = false) {
        self.wrist = wrist; self.tapsReady = tapsReady; self.staysAwake = staysAwake; self.dimmed = dimmed; self.doubleReady = doubleReady
    }
    public var payload: (x: Double,y: Double) {
        let bits = (wrist.isRight ? 1 : 0) | (wrist.crownOnLeft ? 2 : 0) | (tapsReady ? 4 : 0) | (staysAwake ? 8 : 0) | (dimmed ? 16 : 0) | (doubleReady ? 32 : 0)
        return (Double(bits)/255,0)
    }
    public init?(_ frame: CommandFrame) {
        guard frame.kind == .watchReport, let bits = GuidePayload.byte(frame.x), bits < 64, frame.y == 0 else { return nil }
        self.init(wrist: .init(isRight: bits & 1 != 0,crownOnLeft: bits & 2 != 0),tapsReady: bits & 4 != 0,
                  staysAwake: bits & 8 != 0,dimmed: bits & 16 != 0,doubleReady: bits & 32 != 0)
    }
}

/// One update from tap practice, so the Mac can show the same bar and count.
public struct TapProgress: Equatable, Sendable {
    public enum Outcome: UInt8, Sendable {
        case holdStill, tryOne, practiced, accepted, tooSoft, tooHard, moved, tooLong, tooFast, uneven, waiting, done, stopped
        case tooEarly, doubleReady, doubleGood, doubleOne, doubleSlow, doubleUnclear, doubleMoved, doubleHard, doubleSoft, doubleWaiting
    }
    public var outcome: Outcome
    public var count: Int
    /// Tap strength as a fraction of the needed level; 1 is just enough.
    public var strength: Double
    public init(outcome: Outcome = .holdStill,count: Int = 0,strength: Double = 0) {
        self.outcome = outcome; self.count = count; self.strength = strength
    }
    public var payload: (x: Double,y: Double) {
        (Double(Int(outcome.rawValue) << 3 | min(7,max(0,count)))/255,min(1,max(0,strength/4)))
    }
    public init?(_ frame: CommandFrame) {
        guard frame.kind == .tapProgress, let bits = GuidePayload.byte(frame.x), frame.y >= 0,
              let outcome = Outcome(rawValue: UInt8(bits >> 3)), bits & 7 <= GuidedTapSession.needed else { return nil }
        self.init(outcome: outcome,count: bits & 7,strength: frame.y*4)
    }
    public var advice: String {
        switch outcome {
        case .holdStill: return "Hold your hand still for a moment."
        case .tryOne: return "Try one: tap your index finger on your thumb."
        case .practiced: return "Felt that! Now six more, at your own pace."
        case .accepted: return count == 1 ? "Good tap. Relax between taps." : "Good tap."
        case .tooSoft: return "Too soft. Tap firmer, or tighten the band a notch."
        case .tooHard: return "Too strong. Tap a little softer."
        case .moved: return "Your arm moved. Keep it still and only tap your fingers."
        case .tooLong: return "One quick tap, then relax your hand."
        case .tooFast: return "Leave a short pause between taps."
        case .uneven: return "A few taps felt different, so those are being replaced."
        case .waiting: return "No tap felt yet. Tap firmly, and check the band is snug."
        case .done: return "Single and double taps are learned."
        case .stopped: return "Stopped. Start again when you're ready."
        case .tooEarly: return "A little early! Keep your hand still first, then tap."
        case .doubleReady: return "Now double-tap, at your normal speed."
        case .doubleGood: return count == 1 ? "Got both taps. Relax, then again." : "Got both taps."
        case .doubleOne: return "That felt like one tap. Tap twice, with a tiny pause between."
        case .doubleSlow: return "Those were two separate taps. Make them a little quicker."
        case .doubleUnclear: return "Your two taps blend into one. Leave a slightly bigger gap: tap… tap."
        case .doubleMoved: return "Your arm moved. Keep it still and double-tap again."
        case .doubleHard: return "Too strong. Double-tap a little softer."
        case .doubleSoft: return "Too soft. Double-tap a little firmer."
        case .doubleWaiting: return "No double tap felt yet. Tap twice with finger and thumb."
        }
    }
    /// Reached the needed level without being too much.
    public var isStrengthGood: Bool { strength >= 1 && !isTooHard }
    public var isTooHard: Bool { outcome == .tooHard || outcome == .doubleHard }
    public var strengthText: String {
        if isTooHard { return "too strong" }
        return strength <= 0 ? "none yet" : strength >= 1 ? "strong enough ✓" : "\(Int(strength*100))% of the needed strength"
    }
    public var isProblem: Bool {
        [.tooSoft,.tooHard,.moved,.tooLong,.tooFast,.uneven,.waiting,.tooEarly,
         .doubleOne,.doubleSlow,.doubleUnclear,.doubleMoved,.doubleHard,.doubleSoft,.doubleWaiting].contains(outcome)
    }
    public var isGood: Bool { [.practiced,.accepted,.doubleGood,.done].contains(outcome) }
    /// The second half: pairs are being counted instead of single taps.
    public var isDoubleStep: Bool { outcome == .done || outcome.rawValue >= Outcome.doubleReady.rawValue }
    public var goal: Int { isDoubleStep ? DoubleTapRule.pairs : GuidedTapSession.needed }
}

enum GuidePayload {
    static func byte(_ value: Double) -> Int? {
        let scaled = value*255
        guard scaled.isFinite, scaled >= -0.01, abs(scaled-scaled.rounded()) < 0.02 else { return nil }
        return Int(scaled.rounded())
    }
}
