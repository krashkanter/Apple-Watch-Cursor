import Foundation

/// Learns finger taps at the person's own pace. Every good tap is kept; a poor one only
/// produces advice. Uses the live detector and the same thresholds rule as `GuidedTapTrainer`.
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
    private var lastTap = -Double.infinity
    private var lastNews = 0.0
    public init() {}

    private mutating func say(_ outcome: TapProgress.Outcome,strength: Double = 0,at time: Double) -> TapProgress {
        lastNews = time; progress = .init(outcome: outcome,count: taps.count,strength: strength); return progress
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
            _ = detector.process(sample); lastNews = sample.time
            return nil
        }
        let filtered = last+(sample.acceleration-last)*(1-exp(-dt/0.045))
        low = filtered
        let pulse = (sample.acceleration-filtered).magnitude
        recent.append(sample); if recent.count > 220 { recent.removeFirst(40) }
        guard let neededPeak else { return settle(time: sample.time,pulse: pulse,rotation: sample.rotation.magnitude) }
        level = max(pulse/neededPeak,level*exp(-dt/0.25))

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
        rest.append((time,rotation < 0.8 ? pulse : 1)); rest.removeAll { time-$0.time > 1.5 }
        guard let first = rest.first, time-first.time >= 1.4, rest.count >= 90 else { return nil }
        let sorted = rest.map(\.value).sorted(), noise = sorted[Int(Double(sorted.count-1)*0.99)]
        // Prefer a calm rest, then accept an ordinary unsteady hand rather than waiting forever.
        guard noise <= (time-(restStarted ?? time) > 5 ? 0.08 : 0.05) else {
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
        taps.append(recent.filter { time-$0.time <= 1.1 })
        guard taps.count >= Self.needed else { return say(.accepted,strength: strength,at: time) }
        if let result = learn() { calibration = result; return say(.done,strength: strength,at: time) }
        return say(.uneven,strength: strength,at: time)
    }

    /// Replays each kept tap through the live detector at the final threshold. Taps that
    /// would not be recognised in use are dropped; the rest are kept.
    private mutating func learn() -> TapCalibration? {
        func signature(_ samples: [MotionSample],_ threshold: Double) -> TapSignature? {
            var detector = TapDetector(); detector.threshold = threshold; detector.refractoryPeriod = 0.12
            var found: TapSignature?
            for sample in samples { if case .candidate(let value) = detector.process(sample) { found = value } }
            return found
        }
        let peaks = taps.compactMap { signature($0,threshold)?.peak }.sorted()
        guard peaks.count == taps.count, peaks.count >= Self.needed else {
            let base = threshold; taps.removeAll { signature($0,base) == nil }; return nil
        }
        let final = min(0.5,max(threshold,peaks[peaks.count/2]*0.2))
        let kept = taps.compactMap { tap in signature(tap,final).map { (tap,$0) } }
        guard kept.count == taps.count else { taps = kept.map(\.0); return nil }
        guard let profile = TapProfile(signatures: kept.map(\.1)) else {
            // Too inconsistent: drop the taps furthest from the middle one.
            let middle = peaks[peaks.count/2]
            taps = kept.filter { (0.4...2.5).contains($0.1.peak/middle) && $0.1.rotation <= 2 }.map(\.0)
            if taps.count >= Self.needed { taps.removeFirst(2) }
            return nil
        }
        let matching = kept.filter { profile.matches($0.1) }
        guard matching.count == kept.count else { taps = matching.map(\.0); return nil }
        let result = TapCalibration(threshold: final,profile: profile)
        return result.isValid ? result : nil
    }
}
