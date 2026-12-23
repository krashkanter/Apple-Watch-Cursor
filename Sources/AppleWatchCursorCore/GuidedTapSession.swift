import Foundation

/// Learns finger taps at the person's own pace. Every good tap is kept; a poor one only
/// produces advice. Six single taps come first, then four double taps at normal speed, using
/// the same detector as live control. Nothing is ready to save until both are learned.
public struct GuidedTapSession: Sendable {
    public static let needed = 6
    public private(set) var progress = TapProgress()
    /// Live vibration as a fraction of the needed level, decaying so a tap is visible.
    public private(set) var level = 0.0
    public private(set) var calibration: TapCalibration?
    public private(set) var hasPractised = false
    private var detector = TapDetector()
    private var low: Vector3?
    private var lastTime: Double?
    private var rest: [(time: Double,value: Double)] = []
    private var restStarted: Double?
    private var neededPeak: Double?
    private var threshold = 0.025
    private var recent: [MotionSample] = []
    private var taps: [[MotionSample]] = []
    /// The newest tap keeps recording for a moment, so its release is part of what is learned.
    private var captureUntil: Double?
    private var restBlockedUntil = -Double.infinity
    private var lastRestNews = -Double.infinity
    private var noise = 0.0
    private var single: TapCalibration?
    private var singleLates: [Double] = []
    private var singleLength = 0.35
    private var burst: TapBurst?
    private var burstMoved = false, burstHard = false
    private var doubles: [TapBurst.Shape] = []
    private var blended = 0
    private var lastTap = -Double.infinity
    private var lastNews = 0.0
    public var isLearningDoubles: Bool { single != nil && calibration == nil }
    public init() {}

    private mutating func say(_ outcome: TapProgress.Outcome,strength: Double = 0,at time: Double) -> TapProgress {
        lastNews = time; progress = .init(outcome: outcome,count: single == nil ? taps.count : doubles.count,strength: strength); return progress
    }

    /// Returns an update only when there is something new to show.
    public mutating func process(_ sample: MotionSample) -> TapProgress? {
        guard sample.isFinite, calibration == nil else { return nil }
        guard let previous = lastTime, let last = low else { lastTime = sample.time; low = sample.acceleration; lastNews = sample.time; return progress }
        let dt = sample.time-previous
        guard dt > 0 else { return nil }
        lastTime = sample.time
        if dt > 0.06 {
            // Sensor gap: keep every learned tap and carry on when data returns.
            low = sample.acceleration; recent = []; rest = []; restStarted = nil
            _ = detector.process(sample); lastNews = sample.time; captureUntil = nil; burst = nil
            return nil
        }
        let filtered = last+(sample.acceleration-last)*(1-exp(-dt/0.045))
        low = filtered
        let pulse = (sample.acceleration-filtered).magnitude
        recent.append(sample); if recent.count > 220 { recent.removeFirst(40) }
        guard let neededPeak else { return settle(time: sample.time,pulse: pulse,rotation: sample.rotation.magnitude) }
        level = max(pulse/neededPeak,level*exp(-dt/0.25))
        if let single { return pair(sample,single) }
        if let until = captureUntil {
            taps[taps.count-1].append(sample)
            if sample.time >= until { captureUntil = nil; if taps.count >= Self.needed { return finishSingles(at: sample.time) } }
        }

        switch detector.process(sample) {
        case .candidate(let signature): return judge(signature,time: sample.time,needed: neededPeak)
        case .rejected:
            switch detector.lastRejection {
            case "rotation": return say(.moved,at: sample.time)
            case "impact": return say(.tooHard,strength: 4,at: sample.time)
            case "sampleGap": return nil
            default: return say(.tooLong,at: sample.time)
            }
        default: break
        }
        if sample.time-lastNews > 5 { return say(.waiting,at: sample.time) }
        return nil
    }

    private mutating func settle(time: Double,pulse: Double,rotation: Double) -> TapProgress? {
        if restStarted == nil { restStarted = time }
        // A tap or a movement here would count as background shake and make every later tap
        // seem weak, so start this step again instead of measuring through it.
        if pulse > 0.1 || rotation > 0.8 {
            rest = []; restBlockedUntil = time+0.4
            guard time-lastRestNews > 1 else { return nil }
            lastRestNews = time; return say(rotation > 0.8 ? .moved : .tooEarly,at: time)
        }
        guard time >= restBlockedUntil else { return nil }
        rest.append((time,pulse)); rest.removeAll { time-$0.time > 1.5 }
        guard let first = rest.first, time-first.time >= 1.4, rest.count >= 90 else { return nil }
        let sorted = rest.map(\.value).sorted(), waited = time-(restStarted ?? time)
        func level(_ part: Double) -> Double { sorted[Int(Double(sorted.count-1)*part)] }
        noise = level(waited > 12 ? 0.9 : 0.99)
        // Prefer a calm rest, then accept an ordinary unsteady hand rather than waiting forever.
        // One bump far above the rest of the shake is a soft tap, not an unsteady hand.
        guard noise <= (waited > 5 ? 0.08 : 0.05), waited > 12 || noise < 0.03 || noise < level(0.5)*6 else {
            if time-lastNews > 2.5 { return say(.moved,at: time) }
            return nil
        }
        threshold = max(0.025,noise*2)
        neededPeak = max(0.04,threshold*1.6)
        detector.reset(); detector.threshold = threshold; detector.refractoryPeriod = 0.12
        return say(.tryOne,at: time)
    }

    private mutating func judge(_ signature: TapSignature,time: Double,needed: Double) -> TapProgress? {
        let strength = signature.peak/needed
        guard strength >= 1 else {
            // Background shake is not an attempt. Only a real try deserves advice.
            return strength > 0.75 && time-lastNews > 1 ? say(.tooSoft,strength: strength,at: time) : nil
        }
        guard signature.rotation <= 2 else { return say(.moved,strength: strength,at: time) }
        guard time-lastTap >= 0.7 else { lastTap = time; return say(.tooFast,strength: strength,at: time) }
        lastTap = time
        if !hasPractised { hasPractised = true; return say(.practiced,strength: strength,at: time) }
        taps.append(recent.filter { time-$0.time <= 1.1 }); captureUntil = time+0.6
        return say(.accepted,strength: strength,at: time)
    }

    private mutating func finishSingles(at time: Double) -> TapProgress {
        guard let result = learn() else { return say(.uneven,at: time) }
        single = result; burst = nil
        detector.reset(); detector.threshold = result.threshold; detector.refractoryPeriod = 0.12
        // The filter restarts, so let it settle before listening.
        detector.suppress(until: time+0.3); neededPeak = result.profile.reference.peak*0.45
        return say(.doubleReady,at: time)
    }

    /// One pair: everything from the first hit until it has been quiet for a while.
    private mutating func pair(_ sample: MotionSample,_ single: TapCalibration) -> TapProgress? {
        let time = sample.time, reference = single.profile.reference.peak
        switch detector.process(sample) {
        case .began: if burst == nil { burst = TapBurst(start: time); burstMoved = false; burstHard = false }
        case .rejected: burstMoved = burstMoved || detector.lastRejection == "rotation"; burstHard = burstHard || detector.lastRejection == "impact"
        default: break
        }
        guard var current = burst else { return time-lastNews > 6 ? say(.doubleWaiting,at: time) : nil }
        current.add(time: time,pulse: detector.pulse,rotation: sample.rotation.magnitude); burst = current
        let shape = current.shape(reference: reference,maxRotation: single.profile.maxRotation)
        guard time-current.start-shape.late >= 0.75 || time-current.start > 2.2 else { return nil }
        burst = nil
        let strength = shape.peak/(reference*0.45), top = singleLates.max() ?? 0, middle = singleLates.sorted()[singleLates.count/2]
        if burstHard || shape.peak > 1.5 { return say(.doubleHard,strength: 4,at: time) }
        if burstMoved || shape.moved { return say(.doubleMoved,strength: strength,at: time) }
        // Background shake is not an attempt.
        guard strength >= 1 else { return strength > 0.75 ? say(.doubleSoft,strength: strength,at: time) : nil }
        guard shape.late >= DoubleTapRule.earliestDouble(afterSingles: top) else {
            blended += 1
            return say(blended >= 3 ? .doubleUnclear : .doubleOne,strength: strength,at: time)
        }
        guard shape.late-middle <= 0.95 else { return say(.doubleSlow,strength: strength,at: time) }
        blended = 0; doubles.append(shape)
        guard doubles.count >= DoubleTapRule.pairs else { return say(.doubleGood,strength: strength,at: time) }
        guard let rule = DoubleTapRule(singles: singleLates,singleLength: singleLength,doubles: doubles,maxRotation: single.profile.maxRotation) else {
            doubles = []; return say(.doubleUnclear,strength: strength,at: time)
        }
        calibration = .init(threshold: single.threshold,profile: single.profile,double: rule)
        return say(.done,strength: strength,at: time)
    }

    /// Replays each kept tap through the live detector and keeps those it recognises. Uses the
    /// most sensitive threshold that still recognises the most taps: too low a threshold makes
    /// a tap seem to ring for too long, too high a one misses soft taps.
    private mutating func learn() -> TapCalibration? {
        struct Heard { let tap: [MotionSample], signature: TapSignature, start: Double, end: Double }
        func hear(_ tap: [MotionSample],_ threshold: Double) -> Heard? {
            var detector = TapDetector(); detector.threshold = threshold; detector.refractoryPeriod = 0.12
            var start = 0.0
            for sample in tap {
                switch detector.process(sample) {
                case .began: start = sample.time
                case .candidate(let value) where value.peak >= (neededPeak ?? 0): return .init(tap: tap,signature: value,start: start,end: sample.time)
                default: break
                }
            }
            return nil
        }
        let peaks = taps.compactMap { hear($0,threshold)?.signature.peak }.sorted()
        guard let middle = peaks.isEmpty ? nil : peaks[peaks.count/2] else { taps = []; return nil }
        let lowest = max(0.025,noise*1.5,middle*0.2)
        var best: (threshold: Double,profile: TapProfile,heard: [Heard])?
        for part in [0.2,0.25,0.3,0.35,0.4,0.45] {
            let level = min(0.5,max(lowest,middle*part)), heard = taps.compactMap { hear($0,level) }
            guard let profile = TapProfile(signatures: heard.map(\.signature)) else { continue }
            let kept = heard.filter { profile.matches($0.signature) }
            if kept.count > (best?.heard.count ?? 0) { best = (level,profile,kept) }
        }
        guard let best else {
            // Too inconsistent: drop the taps furthest from the middle one.
            let base = threshold
            taps = taps.filter { tap in hear(tap,base).map { (0.4...2.5).contains($0.signature.peak/middle) && $0.signature.rotation <= 2 } ?? false }
            if taps.count >= Self.needed { taps.removeFirst(2) }
            return nil
        }
        // A tap with a much later last hit was really two, and would hide the wearer's double taps.
        let lates = best.heard.map { heard -> Double in
            var detector = TapDetector(), burst = TapBurst(start: heard.start)
            for sample in heard.tap {
                _ = detector.process(sample)
                if sample.time >= heard.start, sample.time <= heard.start+0.75 { burst.add(time: sample.time,pulse: detector.pulse,rotation: sample.rotation.magnitude) }
            }
            return burst.shape(reference: best.profile.reference.peak,maxRotation: best.profile.maxRotation).late
        }
        let typical = lates.sorted()[lates.count/2]
        let even = zip(best.heard,lates).filter { $0.1 <= typical+0.12 }
        guard even.count >= Self.needed else { taps = even.map(\.0.tap); return nil }
        singleLates = even.map(\.1)
        let lengths = even.map { $0.0.end-$0.0.start }.sorted(); singleLength = lengths[lengths.count/2]
        let result = TapCalibration(threshold: best.threshold,profile: best.profile)
        return result.isValid ? result : nil
    }
}
