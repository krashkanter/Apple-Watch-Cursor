import Foundation

/// Decides when the arm is still enough to become the middle of the screen. The limit is
/// always finite: a double tap felt by mistake mid-gesture must not start a moving cursor.
public struct CenteringGate: Sendable {
    public enum Event: Equatable, Sendable { case centered, gaveUp }
    /// Lets the double tap itself fade first.
    public static let settle = 0.6
    public static let hold = 0.35
    /// Together with `settle` this ends inside the Mac's three-second activation grace.
    public static let patience = 2.0
    /// A resting hand measures about 0.1 rad/s; a deliberate movement is well above 0.35.
    public static func limit(after wait: Double) -> Double { wait < 0.8 ? 0.15 : 0.35 }
    private let opens: Double
    private let hasDeadline: Bool
    private var stillSince: Double?
    /// Only a mouse that is waiting to go live has a deadline. Standby can wait for stillness.
    public init(start: Double,hasDeadline: Bool) { opens = start+Self.settle; self.hasDeadline = hasDeadline }
    public mutating func process(time: Double,rotation: Double) -> Event? {
        guard time > opens else { return nil }
        let waited = time-opens
        if rotation < Self.limit(after: waited) {
            if stillSince == nil { stillSince = time }
            if time-(stillSince ?? time) > Self.hold { return .centered }
        } else { stillSince = nil }
        return hasDeadline && waited >= Self.patience ? .gaveUp : nil
    }
}

/// Decides whether the Watch may keep its runtime session. Everything except a live mouse
/// lets go after ten minutes without progress, so a forgotten setup can't drain the battery.
public struct StayAwakePolicy: Sendable {
    public enum Use: Equatable, Sendable {
        case none, live, standby
        /// Swings or taps are being measured.
        case measuring
        /// Setup is open on the Mac, but nothing is being measured.
        case setupPage
    }
    public static let idleLimit = 600.0
    private var lastProgress: Double
    private var stoppedByWearer = false
    public init(now: Double = 0) { lastProgress = now }
    public mutating func progress(at time: Double) { lastProgress = max(lastProgress,time) }
    /// Something was started on purpose, which also ends an earlier pause.
    public mutating func start(at time: Double) { stoppedByWearer = false; progress(at: time) }
    /// Pause on the Watch. An open setup window on the Mac must not override it.
    public mutating func stopByWearer() { stoppedByWearer = true }
    /// Seconds the session may still be held: zero for not at all, nil for no idle limit.
    public func remaining(for use: Use,now: Double) -> Double? {
        switch use {
        case .none: return 0
        case .live: return nil
        case .setupPage where stoppedByWearer: return 0
        case .setupPage, .measuring, .standby: return max(0,Self.idleLimit-(now-lastProgress))
        }
    }
}

public extension GuideState {
    /// True when the Mac asks for a new round of taps. The Mac's counter starts again with
    /// every launch, so the number alone can repeat; entering the step always counts.
    /// Pass nil after a reconnect, when the last state may belong to another launch.
    func startsTaps(after old: GuideState?) -> Bool {
        step == .taps && (old?.step != .taps || old?.attempt != attempt)
    }
    /// Setup moved forward. Arm movement alone, such as walking around, is not progress.
    func isProgress(since old: GuideState) -> Bool {
        step != old.step || (phase != old.phase && (phase == .back || phase == .done))
    }
}
