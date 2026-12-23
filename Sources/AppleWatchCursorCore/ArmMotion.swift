import Foundation

public extension Quaternion {
    func rotate(_ v: Vector3) -> Vector3 {
        let u = Vector3(x,y,z), t = u.cross(v)*2
        return v+t*w+u.cross(t)
    }
    /// Compass direction of the Watch's x axis, which runs along the forearm.
    var forearmHeading: Double { let a = rotate(.init(1,0,0)); return atan2(a.y,a.x) }
    /// Rotation from this pose to another in a level frame that faces along the forearm:
    /// x = forearm twist, y = tilt, z = turn about gravity. Core Motion's horizontal heading
    /// is arbitrary after every sensor start; this frame does not depend on it.
    func leveledRotation(to target: Self) -> Vector3? {
        guard let from = unit, let world = from.rotation(to: target) else { return nil }
        let h = -from.forearmHeading
        return .init(world.x*cos(h)-world.y*sin(h),world.x*sin(h)+world.y*cos(h),world.z)
    }
}

/// Which way the Watch is worn. Learned axes never depend on this; it only lets
/// live feedback name up and down, and notice a swing in the wrong direction.
public struct WristSetup: Codable, Equatable, Sendable {
    public var isRight: Bool
    public var crownOnLeft: Bool
    public init(isRight: Bool = false,crownOnLeft: Bool = false) { self.isRight = isRight; self.crownOnLeft = crownOnLeft }
    /// +1 when the Watch's x axis points at the hand. The reversed-crown layout is
    /// not documented well enough to assert, so up/down is reported without a sign there.
    public var handSign: Double? { crownOnLeft ? nil : isRight ? -1 : 1 }
    public var name: String { isRight ? "Right wrist" : "Left wrist" }
}

/// Measured rotation from rest, in degrees. `total` is the same angle calibration uses.
public struct ArmAngles: Equatable, Sendable {
    public var total: Double
    public var right: Double
    public var up: Double
    public var twist: Double
    /// False when the Watch orientation cannot tell up from down.
    public var upIsSigned: Bool
    public static let zero = Self(total: 0,right: 0,up: 0,twist: 0,upIsSigned: true)
    public init(total: Double,right: Double,up: Double,twist: Double,upIsSigned: Bool = true) {
        self.total = total; self.right = right; self.up = up; self.twist = twist; self.upIsSigned = upIsSigned
    }
    public init?(rest: Quaternion,current: Quaternion,wrist: WristSetup = .init()) {
        guard let v = rest.leveledRotation(to: current) else { return nil }
        let degrees = 180 / Double.pi
        self.init(total: v.magnitude*degrees,right: -v.z*degrees,up: -v.y*(wrist.handSign ?? 1)*degrees,
                  twist: v.x*degrees,upIsSigned: wrist.handSign != nil)
    }
    /// Position for a round gauge: real direction, with distance from the middle equal to `total`.
    public var gauge: PointerOffset {
        let flat = hypot(right,up)
        guard flat > 0.001 else { return .zero }
        // A pure twist has no direction on the gauge, so do not exaggerate a tiny one.
        let scale = min(2,total/flat)
        return .init(x: right*scale,y: -up*scale)
    }
    public func along(_ direction: SwingDirection) -> Double {
        switch direction {
        case .right: return right
        case .down: return upIsSigned ? -up : abs(up)
        }
    }
}

public enum SwingDirection: Int, CaseIterable, Codable, Hashable, Sendable {
    case down, right
    public var title: String { self == .down ? "Down" : "Right" }
    public var instruction: String { self == .down ? "Swing down" : "Swing right" }
    public var opposite: String { self == .down ? "up" : "left" }
}

public struct Swing: Equatable, Sendable {
    public let direction: SwingDirection
    /// Rest-to-furthest rotation in the level forearm frame, in radians.
    public let vector: Vector3
    public let duration: Double
    public var degrees: Double { vector.magnitude*180 / .pi }
    public init(direction: SwingDirection,vector: Vector3,duration: Double) {
        self.direction = direction; self.vector = vector; self.duration = duration
    }
}

/// Measures one swing away from a comfortable rest and back. Rest can be anywhere,
/// and coming back is only used to end the swing: there is no position to match.
public struct SwingDetector: Sendable {
    public enum Stage: Equatable, Sendable { case resting, ready, moving, returning, complete }
    public enum Event: Equatable, Sendable {
        case ready, moving, reached, completed(Swing), tooShort(Double), offCourse(twist: Bool), interrupted
    }
    public static let gapLimit = 0.4
    public let direction: SwingDirection
    public let target: Double
    public let wrist: WristSetup
    /// False after one off-course swing: then any swing that isn't the opposite way counts.
    public let strict: Bool
    public private(set) var stage: Stage = .resting
    public private(set) var angles = ArmAngles.zero
    public private(set) var peak = 0.0
    private var peakTwist = 0.0
    /// 0...1 while a hold is being counted.
    public private(set) var holdProgress = 0.0
    /// How much the arm is wobbling, in degrees.
    public private(set) var wobble = 0.0
    public private(set) var isSteady = false
    private var anchor: Quaternion?
    private var samples: [(time: Double,pose: Quaternion)] = []
    private var swing: [(total: Double,vector: Vector3)] = []
    private var stageSince: Double?
    private var heldSince: Double?
    private var movingAt = 0.0
    private var ignoreUntil = -Double.infinity
    public init(direction: SwingDirection,target: Double = PointingSession.normalTarget,wrist: WristSetup = .init(),strict: Bool = true) {
        self.direction = direction; self.target = target; self.wrist = wrist; self.strict = strict
    }
    /// The arm is going the opposite way. People often wind up like this before the real
    /// swing, so it is ignored rather than failed, and never learned.
    public var isOpposite: Bool { angles.total > 6 && angles.along(direction) < -0.4*angles.total }
    /// Far enough, but mostly sideways or a twist, so distance is not what's missing.
    public var isOffCourse: Bool { !isOpposite && angles.total >= target && angles.along(direction) < 0.5*angles.total }

    /// How long the current stage has lasted, on the sample clock.
    public var stageAge: Double {
        guard let stageSince, let last = samples.last else { return 0 }
        return last.time-stageSince
    }
    /// Raised arms wobble. Start strict for a clean rest, then relax instead of blocking.
    public static func wobbleLimit(after wait: Double) -> Double { wait < 3 ? 1.2 : wait < 6 ? 2.2 : 3.5 }

    /// Follow the arm without counting a hold yet, e.g. while a result is being shown.
    public mutating func ignoreHolds(until time: Double) { ignoreUntil = time }

    /// Adopts the current pose as rest when another device has already accepted the hold.
    public mutating func acceptHold() {
        guard stage == .resting, let last = samples.last, let mean = Quaternion.mean(recent(last.time).map(\.pose)) else { return }
        anchor = mean; holdProgress = 1; enter(.ready,at: last.time)
    }

    private mutating func enter(_ next: Stage,at time: Double) { stage = next; stageSince = time }
    private mutating func rest(at time: Double) {
        anchor = nil; swing = []; peak = 0; peakTwist = 0; heldSince = nil; holdProgress = 0; enter(.resting,at: time)
    }
    /// The arm has stayed within 1.5 degrees for most of a second.
    private var isParked: Bool {
        guard let last = samples.last, let old = samples.first(where: { last.time-$0.time <= 0.85 }), last.time-old.time >= 0.7 else { return false }
        // Every sample, not just the ends: a quick turnaround passes the same place twice.
        return samples.allSatisfy { last.time-$0.time > 0.85 || ($0.pose.distance(to: last.pose) ?? .infinity)*180 / .pi < 1.5 }
    }

    public mutating func process(time: Double,pose: Quaternion) -> Event? {
        guard time.isFinite, let pose = pose.unit, stage != .complete else { return nil }
        var interrupted = false
        if let last = samples.last {
            guard time > last.time else { return nil }
            if time-last.time > Self.gapLimit { samples = []; rest(at: time); interrupted = true }
        }
        if stageSince == nil { stageSince = time }
        samples.append((time,pose)); samples.removeAll { time-$0.time > 1 }
        measureWobble(time)
        if interrupted { anchor = pose; angles = .zero; return .interrupted }

        if stage == .resting {
            // Follow slowly so the marker shows movement right away, before a hold counts.
            if let old = anchor {
                let sign = old.x*pose.x+old.y*pose.y+old.z*pose.z+old.w*pose.w < 0 ? -1.0 : 1.0, k = 0.04
                anchor = Quaternion(old.x+(pose.x*sign-old.x)*k,old.y+(pose.y*sign-old.y)*k,
                                    old.z+(pose.z*sign-old.z)*k,old.w+(pose.w*sign-old.w)*k).unit
            } else { anchor = pose }
            angles = anchor.flatMap { ArmAngles(rest: $0,current: pose,wrist: wrist) } ?? .zero
            guard time >= ignoreUntil, isSteady else { heldSince = nil; holdProgress = 0; return nil }
            if heldSince == nil { heldSince = time }
            holdProgress = min(1,(time-(heldSince ?? time))/0.4)
            guard holdProgress >= 1, let mean = Quaternion.mean(recent(time).map(\.pose)) else { return nil }
            anchor = mean; angles = ArmAngles(rest: mean,current: pose,wrist: wrist) ?? .zero
            enter(.ready,at: time); return .ready
        }

        guard let anchor, let vector = anchor.leveledRotation(to: pose),
              let now = ArmAngles(rest: anchor,current: pose,wrist: wrist) else { return nil }
        angles = now
        if stage == .ready {
            guard now.total > 4 else { return nil }
            movingAt = time; swing = []; peak = 0; enter(.moving,at: time)
            return .moving
        }
        let opposite = isOpposite
        if !opposite {
            swing.append((now.total,vector)); if swing.count > 900 { swing.removeFirst(300) }
            if now.total > peak { peak = now.total; peakTwist = abs(now.twist) }
        }
        if stage == .moving {
            if !opposite, now.total >= target {
                if !isOffCourse || !strict { enter(.returning,at: time); return .reached }
                // Clearly past the target, but not in this direction.
                if now.total >= target*1.3 { let twist = abs(now.twist) > 0.7*now.total; rest(at: time); return .offCourse(twist: twist) }
                return nil
            }
            if peak >= 8, now.total < peak*0.4 {
                let best = peak, twist = peakTwist > 0.7*peak
                rest(at: time)
                // Reaching the target the right way ends this stage, so a swing that was long
                // enough and is still here went elsewhere. Asking for more would be wrong.
                return best >= target ? .offCourse(twist: twist) : .tooShort(best)
            }
            // A small drift that settles is a new resting place, not a failed swing.
            // So is pausing at the far side before starting, as many people do.
            if peak < 8 || opposite, stageAge > 0.8, isParked {
                angles = .zero; self.anchor = pose; swing = []; peak = 0; enter(.ready,at: time)
            }
            return nil
        }
        // Coming back ends the swing. Staying out there also counts, so nobody waits.
        guard now.total <= peak*0.55 || (stageAge >= 1 && isParked) else { return nil }
        let far = swing.filter { $0.total >= peak*0.92 }
        let sum = far.reduce(Vector3(0,0,0)) { $0+$1.vector }
        stage = .complete
        return .completed(.init(direction: direction,vector: sum*(1/Double(max(1,far.count))),duration: time-movingAt))
    }

    private func recent(_ time: Double) -> [(time: Double,pose: Quaternion)] { samples.filter { time-$0.time <= 0.26 } }
    private mutating func measureWobble(_ time: Double) {
        let window = recent(time)
        guard window.count >= 4, let first = window.first, time-first.time >= 0.18,
              let mean = Quaternion.mean(window.map(\.pose)) else { isSteady = false; return }
        let variance = window.reduce(0.0) { $0+pow(mean.distance(to: $1.pose) ?? .infinity,2) }/Double(window.count)
        wobble = sqrt(variance)*180 / .pi
        isSteady = wobble <= Self.wobbleLimit(after: stage == .resting ? stageAge : 0)
    }
}

/// The whole pointing calibration: two swings, kept independently.
public struct PointingSession: Sendable {
    public enum Event: Equatable, Sendable {
        case go, reached, accepted(Swing), retry(String), interrupted, finished(OrientationCalibrationProfile)
    }
    public static let normalTarget = 15.0
    public static let easyTarget = 11.0
    public private(set) var wrist: WristSetup
    public private(set) var step: SwingDirection? = .down
    public private(set) var results: [SwingDirection: Swing] = [:]
    public private(set) var detector: SwingDetector
    /// Counts every new attempt, so a companion display can restart its own measurement.
    public private(set) var attempt: UInt8 = 1
    public private(set) var note: String?
    private var target = Self.normalTarget
    private var shortTries = 0
    private var directionTries = 0
    public init(wrist: WristSetup = .init()) {
        self.wrist = wrist; detector = SwingDetector(direction: .down,target: Self.normalTarget,wrist: wrist)
    }
    public var isFinished: Bool { step == nil }
    public mutating func setWrist(_ wrist: WristSetup) {
        guard wrist != self.wrist else { return }
        self.wrist = wrist; if step != nil { newAttempt() }
    }
    public mutating func startOver() { let next = attempt &+ 1; self = Self(wrist: wrist); attempt = next }
    public mutating func redo(_ direction: SwingDirection) {
        results[direction] = nil; begin(direction)
    }
    public mutating func redoCurrent() { if let step { begin(step) } }
    private mutating func begin(_ direction: SwingDirection) {
        step = direction; note = nil; target = Self.normalTarget; shortTries = 0; directionTries = 0; newAttempt()
    }
    private mutating func newAttempt() {
        guard let step else { return }
        attempt &+= 1
        detector = SwingDetector(direction: step,target: target,wrist: wrist,strict: directionTries < 1)
    }
    private mutating func retry(_ reason: String,at time: Double) -> Event {
        note = reason; newAttempt(); detector.ignoreHolds(until: time+0.6); return .retry(reason)
    }
    public mutating func process(time: Double,pose: Quaternion) -> Event? {
        guard let step, let event = detector.process(time: time,pose: pose) else { return nil }
        switch event {
        case .ready: return .go
        case .moving: return nil
        case .reached: note = nil; return .reached
        case .interrupted: attempt &+= 1; return .interrupted
        case .tooShort(let degrees):
            shortTries += 1
            let measured = "That was \(Int(degrees.rounded()))°"
            if shortTries >= 2, target > Self.easyTarget {
                target = Self.easyTarget
                return retry("\(measured). A smaller swing is fine: \(Int(target))° is enough now.",at: time)
            }
            return retry("\(measured). Go a little further, to \(Int(target))°.",at: time)
        case .offCourse(let twist):
            directionTries += 1
            return retry(twist ? "That was mostly a wrist twist. Move your whole forearm \(step.title.lowercased())."
                         : "That didn't go \(step.title.lowercased()) much. Swing straight \(step.title.lowercased()).",at: time)
        case .completed(let swing):
            guard swing.degrees <= 100 else {
                return retry("That was \(Int(swing.degrees.rounded()))°, much more than needed. About 30° is plenty.",at: time)
            }
            var proposed = results; proposed[step] = swing
            if let down = proposed[.down], let right = proposed[.right],
               (try? OrientationCalibrationProfile.train(down: down,right: right)) == nil {
                let apart = OrientationCalibrationProfile.degreesApart(down.vector,right.vector) ?? 0
                let other = step == .right ? "down" : "right"
                return retry("Too close to your \(other) swing (only \(Int(apart.rounded()))° apart). Swing straight \(step.title.lowercased()) from your elbow.",at: time)
            }
            results = proposed; note = nil
            if let next = SwingDirection.allCases.first(where: { results[$0] == nil }) {
                begin(next); detector.ignoreHolds(until: time+0.8); return .accepted(swing)
            }
            self.step = nil
            guard let down = results[.down], let right = results[.right],
                  let profile = try? OrientationCalibrationProfile.train(down: down,right: right) else { return nil }
            return .finished(profile)
        }
    }
    /// One plain sentence that always says what is needed next.
    public var guidance: String {
        guard let step else { return "Both swings are saved." }
        switch detector.stage {
        case .resting:
            if detector.isSteady { return "Keep still, nearly there." }
            if detector.stageAge > 2.5 {
                return String(format: "A bit shaky (%.1f°). Try resting your elbow on the desk.",detector.wobble)
            }
            return "Rest your arm where it's comfortable and hold still."
        case .ready: return "Go! \(step.instruction) from your elbow, then come back."
        case .moving:
            if detector.isOpposite { return "That's \(step.opposite). Now swing \(step.title.lowercased()), past the middle." }
            if detector.isOffCourse { return "Not quite that way. Swing straight \(step.title.lowercased())." }
            let left = max(1,Int((detector.target-detector.angles.total).rounded(.up)))
            return detector.stageAge > 2.5 ? "Keep going \(step.title.lowercased()), \(left)° more." : "\(left)° more…"
        case .returning, .complete: return "That's far enough. Go back to where you started."
        }
    }
}

public extension OrientationCalibrationProfile {
    /// Comfortable reach becomes the screen edge, within limits that keep the cursor
    /// neither twitchy after a small swing nor tiring after a very large one.
    static let reachLimits = (18.0 * Double.pi/180)...(35.0 * Double.pi/180)

    static func degreesApart(_ a: Vector3,_ b: Vector3) -> Double? {
        let product = a.magnitude*b.magnitude
        guard product.isFinite, product > 0 else { return nil }
        return acos(min(1,max(0,abs(a.dot(b))/product)))*180 / .pi
    }
    static func train(down: Swing,right: Swing) throws -> Self {
        func reach(_ v: Vector3) throws -> Vector3 {
            let length = v.magnitude
            guard length.isFinite, length >= 0.12, length < 3 else { throw AxisCalibrationError.tooSmall }
            return v*(min(reachLimits.upperBound,max(reachLimits.lowerBound,length))/length)
        }
        let h = try reach(right.vector), v = try reach(down.vector)
        let hh = h.dot(h), vv = v.dot(v), hv = h.dot(v), det = hh*vv-hv*hv
        guard h.cross(v).magnitude/(h.magnitude*v.magnitude) > AxisCalibrationProfile.minimumAxisSine,
              det.isFinite, det > 1e-9 else { throw AxisCalibrationError.similarAxes }
        let result = Self(horizontal: (h*vv-v*hv)*(1/det),vertical: (v*hh-h*hv)*(1/det),leveled: true)
        guard result.isValid else { throw AxisCalibrationError.tooSmall }
        return result
    }
}

/// Turns frame arrival times into something a person can act on.
public struct SignalMeter: Sendable {
    public enum State: String, Equatable, Sendable { case live, patchy, asleep }
    private var times: [Double] = []
    public init() {}
    public mutating func reset() { times = [] }
    public mutating func frame(at time: Double) {
        guard time.isFinite, times.last.map({ time >= $0 }) ?? true else { return }
        times.append(time); times.removeAll { time-$0 > 1 }
    }
    public func rate(now: Double) -> Int { times.filter { now-$0 <= 1 && now >= $0 }.count }
    public func state(now: Double) -> State {
        guard let last = times.last, now-last <= 1 else { return .asleep }
        return now-last > SwingDetector.gapLimit || (times.first.map { now-$0 > 0.8 } == true && rate(now: now) < 12) ? .patchy : .live
    }
}

/// A few targets to rest the dot on. Hovering is enough, so it also works before taps do.
public struct TargetPractice: Sendable {
    public static let targets: [PointerOffset] = [.init(x: 0.55,y: -0.5),.init(x: -0.6,y: 0.45),.init(x: -0.5,y: -0.55),.init(x: 0.6,y: 0.5)]
    public static let radius = 0.2
    public static let dwell = 0.5
    public private(set) var hits = 0
    /// 0...1 while the dot rests on the current target.
    public private(set) var progress = 0.0
    public private(set) var startedAt: Double?
    public private(set) var finishedAt: Double?
    private var insideSince: Double?
    private var last = -Double.infinity
    public init() {}
    public var current: PointerOffset? { hits < Self.targets.count ? Self.targets[hits] : nil }
    public var seconds: Double? { startedAt.flatMap { start in finishedAt.map { $0-start } } }
    public mutating func process(time: Double,offset: PointerOffset) {
        guard let target = current, time.isFinite, time > last else { return }
        if time-last > 0.5 { insideSince = nil }
        last = time; if startedAt == nil { startedAt = time }
        guard hypot(offset.x-target.x,offset.y-target.y) <= Self.radius else { insideSince = nil; progress = 0; return }
        if insideSince == nil { insideSince = time }
        progress = min(1,(time-(insideSince ?? time))/Self.dwell)
        guard progress >= 1 else { return }
        hits += 1; progress = 0; insideSince = nil
        if current == nil { finishedAt = time }
    }
}
