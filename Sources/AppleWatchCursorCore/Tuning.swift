import Foundation

/// Tap times the wearer sets by hand. They replace the learned ones.
public struct TapTuning: Codable, Equatable, Sendable {
    public static let singleRange = 0.10...0.60
    public static let windowRange = 0.30...1.20
    /// The longest burst that is still one tap.
    public let single: Double
    /// How long to wait for a second tap after the first.
    public let window: Double
    /// Rounded to 10 ms and always inside the safe ranges, with single below window.
    public init(single: Double,window: Double) {
        func fit(_ v: Double,_ r: ClosedRange<Double>,_ fallback: Double) -> Double { v.isFinite ? (min(r.upperBound,max(r.lowerBound,v))*100).rounded()/100 : fallback }
        let s = fit(single,Self.singleRange,0.37)
        self.single = s; self.window = max(fit(window,Self.windowRange,0.6),((s+0.1)*100).rounded()/100)
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(single: try c.decode(Double.self,forKey: .single),window: try c.decode(Double.self,forKey: .window))
    }
    public init(learned calibration: TapCalibration?) {
        self.init(single: calibration?.double?.singleHigh ?? 0.37,window: calibration?.double?.pairWindow ?? 0.6)
    }
    var bytes: [UInt8] { [UInt8((single*100).rounded()),UInt8((window*100).rounded())] }
    init?(bytes: [UInt8]) {
        guard bytes.count == 2 else { return nil }
        self.init(single: Double(bytes[0])/100,window: Double(bytes[1])/100)
        guard self.bytes == bytes else { return nil }
    }
    /// Sent by the Watch, in half seconds so both fit the -1...1 payload.
    public var payload: (x: Double,y: Double) { (single/2,window/2) }
    public init?(_ frame: CommandFrame) {
        guard frame.kind == .tapTuning, frame.x > 0, frame.y > 0 else { return nil }
        self.init(single: frame.x*2,window: frame.y*2)
    }
}

/// A change the Mac asks the Watch to make.
public enum TuningRequest: Equatable, Sendable {
    case useLearned, set(TapTuning)
    var bytes: [UInt8] { if case .set(let t) = self { return t.bytes }; return [0,0] }
    init?(bytes: [UInt8]) {
        if bytes == [0,0] { self = .useLearned } else if let t = TapTuning(bytes: bytes) { self = .set(t) } else { return nil }
    }
}

/// Makes slow movement precise and fast movement reach further. The result drifts from the
/// absolute position, until Recenter.
public struct PointerAccelerator: Sendable {
    private var last = PointerOffset.zero
    private var position = PointerOffset.zero
    private var speed = 0.0
    private var trail: [(raw: PointerOffset,position: PointerOffset)] = []
    public init() {}
    public mutating func reset(to start: PointerOffset = .zero) { self = Self(); last = start; position = start }
    /// `target` is where the arm points, before smoothing. A click names its place that way.
    public mutating func move(to next: PointerOffset,target: PointerOffset,dt: Double,strength: Double) -> PointerOffset {
        let dx = next.x-last.x, dy = next.y-last.y, s = min(1,max(0,strength.isFinite ? strength : 0))
        last = next
        var gain = 1.0
        if dt > 0, dt < 0.2 {
            speed += (hypot(dx,dy)/max(0.02,dt)-speed)*0.3
            let t = min(1,max(0,(speed-0.3)/2.2)), fast = t*t*(3-2*t)
            gain = (1-0.6*s)*(1-fast)+(1+1.5*s)*fast
        } else { speed = 0 }
        position = .init(x: min(1,max(-1,position.x+dx*gain)),y: min(1,max(-1,position.y+dy*gain)))
        trail.append((target,position)); if trail.count > 100 { trail.removeFirst(20) }
        return position
    }
    /// Where the pointer was when the arm pointed at `raw`, most recent first.
    public func place(of raw: PointerOffset) -> PointerOffset {
        trail.last { hypot($0.raw.x-raw.x,$0.raw.y-raw.y) < 0.002 }?.position ?? position
    }
}
