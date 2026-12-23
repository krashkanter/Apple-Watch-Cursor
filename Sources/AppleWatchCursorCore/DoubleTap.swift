import Foundation

/// The vibration after a tap starts. One finger tap has two hits, the press and the
/// release, so counting hits can't tell a double tap from a single one. When the last
/// strong hit lands can: a second tap always adds a later press and release.
public struct TapBurst: Sendable {
    public struct Shape: Equatable, Sendable {
        /// Seconds from the start to the last strong hit.
        public var late: Double
        public var peak: Double
        public var rotation: Double
        /// Strong vibration while the wrist was turning, which is arm movement and not a tap.
        public var moved: Bool
    }
    /// A hit is strong at this share of the burst's own peak, and of the learned peak.
    public static let strong = 0.35
    public let start: Double
    private var series: [(time: Double,pulse: Double,rotation: Double)] = []
    public init(start: Double) { self.start = start }
    public mutating func add(time: Double,pulse: Double,rotation: Double) { series.append((time,pulse,rotation)) }
    public func shape(reference: Double,maxRotation: Double) -> Shape {
        let still = series.filter { $0.rotation <= maxRotation }
        let peak = still.map(\.pulse).max() ?? 0, level = Self.strong*max(peak,reference)
        let late = still.last { $0.pulse >= level }.map { $0.time-start } ?? 0
        return .init(late: late,peak: peak,rotation: still.filter { $0.time-start <= late+0.05 }.map(\.rotation).max() ?? 0,
                     moved: series.contains { $0.rotation > maxRotation && $0.pulse >= level })
    }
}

/// How this wearer's double taps differ from their single taps. Only made when they do.
public struct DoubleTapRule: Codable, Equatable, Sendable {
    public enum Verdict: Equatable, Sendable { case single, double, ambiguous }
    /// Seconds to the last strong hit. Up to `singleHigh` is one tap; from `doubleLow` to
    /// `doubleHigh` is two. Between them it could be either, so nothing happens.
    public let singleTypical: Double
    public let singleHigh: Double
    public let doubleLow: Double
    public let doubleHigh: Double
    /// How long to wait for a second tap that is separate from the first.
    public let pairWindow: Double
    public let maxRotation: Double
    /// Typical time between the two taps, for diagnostics.
    public let typicalGap: Double
    public static let pairs = 4
    public static let windowLimits = 0.5...0.8
    /// A pair must end at least this much later than any learned single tap.
    public static let separation = 0.1
    /// Single taps differ more from day to day than within one setup: the same wearer's last
    /// strong hit came at 0.05-0.22 s in one recording and 0.26-0.36 s in another. Anything up
    /// to here stays a single tap, however short the singles in this setup were.
    public static let singleReach = 0.37
    /// The earliest last hit that is safely two taps.
    public static func earliestDouble(afterSingles latest: Double) -> Double { max(latest,singleReach)+separation }

    public var isValid: Bool {
        [singleTypical,singleHigh,doubleLow,doubleHigh,pairWindow,maxRotation,typicalGap].allSatisfy(\.isFinite) &&
        singleHigh >= Self.singleReach && singleHigh < doubleLow && doubleLow < doubleHigh && doubleHigh < 3 &&
        Self.windowLimits.contains(pairWindow) && (0.5...3).contains(maxRotation)
    }
    /// Set by hand. The wearer decides the margin, but one burst still has only one meaning.
    init(tuning: TapTuning,calibration: TapCalibration) {
        let learned = calibration.double
        singleHigh = tuning.single; singleTypical = min(learned?.singleTypical ?? tuning.single*0.7,tuning.single)
        doubleLow = tuning.single+0.02; doubleHigh = max(learned?.doubleHigh ?? 0,tuning.single+tuning.window+0.3)
        pairWindow = tuning.window; typicalGap = learned?.typicalGap ?? 0.3
        maxRotation = min(3,max(0.5,learned?.maxRotation ?? calibration.profile.maxRotation))
    }
    /// Nil when the two can't be told apart reliably.
    public init?(singles: [Double],singleLength: Double,doubles: [TapBurst.Shape],maxRotation: Double) {
        let sorted = singles.sorted()
        guard sorted.count >= 6, doubles.count >= Self.pairs, let latest = sorted.last,
              let first = doubles.map(\.late).min(), let last = doubles.map(\.late).max(),
              first >= Self.earliestDouble(afterSingles: latest) else { return nil }
        let top = max(latest,Self.singleReach), room = first-top, middle = sorted[sorted.count/2]
        singleTypical = middle; singleHigh = top+min(0.12,room*0.3); doubleLow = top+min(0.25,room*0.6)
        doubleHigh = last+0.35
        let gaps = doubles.map { $0.late-middle }.sorted()
        typicalGap = gaps[gaps.count/2]
        pairWindow = min(Self.windowLimits.upperBound,max(Self.windowLimits.lowerBound,(gaps.last ?? 0)-singleLength+0.15))
        self.maxRotation = min(3,max(maxRotation,(doubles.map(\.rotation).max() ?? 0)*1.3))
        guard isValid else { return nil }
    }
    /// `tapsMatched` counts separate pulses that each matched the learned single tap.
    public func verdict(late: Double,tapsMatched: Int) -> Verdict {
        if late <= singleHigh { return .single }
        guard late >= doubleLow else { return .ambiguous }
        return late <= doubleHigh || tapsMatched >= 2 ? .double : .ambiguous
    }
}

/// Turns sensor samples into clicks and mode switches. A calibration without a double-tap
/// rule behaves exactly as before; with one, each burst gives a click, a switch or nothing.
public struct TapInterpreter: Sendable {
    public enum Event: Equatable, Sendable {
        case began, detected
        case action(TapGestureRecognizer.Action)
        /// Numbers only, for the local journal.
        case note(String,String)
    }
    private static let quiet = 0.18
    private var detector: TapDetector
    private let threshold: Double
    private let profile: TapProfile?
    private var rule: DoubleTapRule?
    private let calibration: TapCalibration?
    private var gestures = TapGestureRecognizer()
    private var burst: TapBurst?
    private var matched = 0
    private var deadline = 0.0
    private var firstMatch: Double?
    private var cooldownUntil = -Double.infinity
    private var lastDetected: Double?
    private var lastNote = -Double.infinity

    public init(calibration: TapCalibration?,tuning: TapTuning? = nil) {
        self.calibration = calibration
        threshold = calibration?.threshold ?? 0.025; profile = calibration?.profile
        rule = calibration?.doubleRule
        detector = TapDetector(); detector.threshold = threshold; detector.refractoryPeriod = 0.12
        if let tuning { tune(tuning) }
    }
    /// Applies at once and drops a half-finished gesture.
    public mutating func tune(_ tuning: TapTuning?) {
        cancelPending()
        rule = calibration.flatMap { c in tuning.map { DoubleTapRule(tuning: $0,calibration: c) } ?? c.doubleRule }
    }
    public var isCandidateActive: Bool { detector.isCandidateActive }
    /// When the tap that may become a click was felt. The click belongs where the cursor was then.
    public var pendingSince: Double? { rule == nil ? (gestures.hasPendingTap ? lastDetected : nil) : firstMatch }
    public mutating func suppress(until: Double) { detector.suppress(until: until); close() }
    /// Forget a half-finished gesture, but keep the sensor filter running.
    public mutating func cancelPending() { gestures.cancelPending(); close() }
    public mutating func resetGestures() { gestures.reset(); close(); cooldownUntil = -.infinity }
    private mutating func close() { burst = nil; matched = 0; firstMatch = nil }

    public mutating func process(_ sample: MotionSample) -> [Event] {
        guard sample.isFinite else { return [] }
        var events: [Event] = []
        let time = sample.time, observation = detector.process(sample)
        noteIgnored(sample,observation,&events)
        guard let rule, let profile else { legacy(observation,time,&events); return events }

        if case .rejected? = observation, detector.lastRejection == "sampleGap" { note("tap.rejected","sampleGap",&events); close(); return events }
        if case .began? = observation {
            events.append(.began)
            if burst == nil {
                if time >= cooldownUntil { burst = TapBurst(start: time); deadline = time+0.45+rule.pairWindow }
                else { note("tap.ignored","cooldown",&events) }
            }
        }
        guard var current = burst else { return events }
        current.add(time: time,pulse: detector.pulse,rotation: sample.rotation.magnitude); burst = current
        switch observation {
        case .candidate(let signature)?:
            if profile.matches(signature) {
                matched += 1; events.append(.detected)
                if firstMatch == nil { firstMatch = time; deadline = time+rule.pairWindow }
            } else { note("tap.rejected","signature "+Self.text(signature,profile),&events) }
        case .rejected?: note("tap.rejected",detector.rejectionSummary,&events)
        default: break
        }

        let shape = current.shape(reference: profile.reference.peak,maxRotation: rule.maxRotation)
        let sinceHit = time-current.start-shape.late, verdict = rule.verdict(late: shape.late,tapsMatched: matched)
        let numbers = String(format: "late=%.2f gap=%.2f peak=%.3f rot=%.2f moved=%d taps=%d",shape.late,max(0,shape.late-rule.singleTypical),shape.peak,shape.rotation,shape.moved ? 1 : 0,matched)
        let tapSized = (0.45...2.2).contains(shape.peak/profile.reference.peak)
        // Two taps never come with a strong shake from a turning arm.
        if verdict == .double, tapSized, !shape.moved, sinceHit >= Self.quiet {
            close(); cooldownUntil = time+0.7
            note("tap.double",numbers,&events); events.append(.action(.toggleControl)); return events
        }
        // Wait out a hit or a pulse that is still going on, but never for long.
        guard time >= deadline, (sinceHit >= Self.quiet && !detector.isCandidateActive) || time >= deadline+0.6 else { return events }
        let click = verdict == .single && matched > 0
        close()
        if click { note("tap.single",numbers,&events); events.append(.action(.singleClick)) }
        else if verdict != .single { note("tap.ambiguous",numbers,&events) }
        return events
    }

    private mutating func legacy(_ observation: TapObservation?,_ time: Double,_ events: inout [Event]) {
        func add(_ action: TapGestureRecognizer.Action?) { if let action { events.append(.action(action)) } }
        switch observation {
        case .began?: gestures.began(time: time); events.append(.began)
        case .candidate(let signature)?:
            if profile?.matches(signature) == true {
                if let lastDetected, time-lastDetected < 3 { note("tap.pair",String(format: "gap=%.2f",time-lastDetected),&events) }
                events.append(.detected); lastDetected = time; add(gestures.recognized(time: time))
            } else {
                if let profile { note("tap.rejected","signature "+Self.text(signature,profile),&events) }
                add(gestures.rejected(time: time))
            }
        case .rejected?: note("tap.rejected",detector.rejectionSummary,&events); add(gestures.rejected(time: time))
        case nil: break
        }
        add(gestures.poll(time: time))
    }
    private static func text(_ s: TapSignature,_ p: TapProfile) -> String {
        String(format: "peak=%.3f/%.3f energy=%.3f/%.3f len=%.2f/%.2f rot=%.2f",s.peak,p.reference.peak,s.energy,p.reference.energy,s.duration,p.reference.duration,s.rotation)
    }
    private mutating func note(_ name: String,_ detail: String,_ events: inout [Event]) { events.append(.note(name,detail)) }
    /// A tap-sized pulse the detector never started on leaves no other trace.
    private mutating func noteIgnored(_ sample: MotionSample,_ observation: TapObservation?,_ events: inout [Event]) {
        guard observation == nil, burst == nil, !detector.isCandidateActive, let profile,
              detector.pulse >= profile.reference.peak*0.45, sample.time-lastNote > 0.5 else { return }
        lastNote = sample.time
        let reason = detector.isSuppressed(at: sample.time) ? "suppressed" : sample.rotation.magnitude >= 1.2 ? "rotation" : "notQuiet"
        note("tap.ignored",String(format: "%@ peak=%.3f rot=%.2f",reason,detector.pulse,sample.rotation.magnitude),&events)
    }
}
