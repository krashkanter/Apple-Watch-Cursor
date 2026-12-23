import SwiftUI
import AppleWatchCursorCore

private let mint = Color(red: 0.54, green: 0.94, blue: 0.78)

/// Pointing setup: a live gauge, two swings, and the measured results.
struct AxisCalibrationView: View {
    @ObservedObject var model: MacPilotModel
    @ObservedObject var gauge: LiveGauge
    private var live: Bool { gauge.signal == .live || gauge.signal == .patchy }
    private var headline: String {
        switch model.pointingState {
        case .idle: return "Two easy arm swings"
        case .waiting: return "Waiting for your Watch"
        case .stopped: return "Setup stopped"
        case .done: return "Pointing is set up"
        case .measuring:
            if !live { return "Your Watch is asleep" }
            switch gauge.snapshot.stage {
            case .resting: return gauge.snapshot.hold > 0 ? "Hold…" : "Rest and hold still"
            case .ready, .moving: return model.pointingStep?.instruction ?? "Swing"
            case .returning, .complete: return "Got it! Come back"
            }
        }
    }
    private var detail: String {
        switch model.pointingState {
        case .idle: return "Rest your forearm where it's comfortable. You'll swing it down and come back, then swing right and come back. Your cursor won't move."
        case .waiting: return model.paired ? "Raise your wrist and open Apple-Watch-Cursor. This continues by itself." : "Reconnecting. Keep your Watch near the Mac. This continues by itself."
        case .stopped: return model.pointingProblem
        case .done: return "Next, try it with a practice dot. Not happy with a swing? Redo just that one."
        case .measuring: return live ? gauge.snapshot.guidance : "Raise your wrist or tap the Watch screen. Finished swings are kept, and this continues by itself."
        }
    }
    private var good: Bool { model.pointingState == .done || (model.pointingState == .measuring && live && [.returning,.complete].contains(gauge.snapshot.stage)) }
    var body: some View {
        HStack(alignment: .center,spacing: 30) {
            SwingDial(snapshot: gauge.snapshot,direction: model.pointingStep ?? .right,
                      active: model.pointingState == .measuring && live,done: model.pointingState == .done)
                .frame(width: 290,height: 290)
            VStack(alignment: .leading,spacing: 16) {
                VStack(alignment: .leading,spacing: 6) {
                    Label(headline,systemImage: good ? "checkmark.circle.fill" : icon)
                        .font(.system(size: 25,weight: .bold,design: .rounded)).foregroundStyle(good ? mint : .white)
                        .fixedSize(horizontal: false,vertical: true)
                    Text(detail).font(.title3).foregroundStyle(.white.opacity(0.85))
                        .fixedSize(horizontal: false,vertical: true).frame(minHeight: 66,alignment: .top)
                }.accessibilityElement(children: .combine)
                if model.pointingState == .measuring, let note = model.pointingNote {
                    Label(note,systemImage: "arrow.counterclockwise.circle.fill").font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false,vertical: true)
                }
                Divider()
                ForEach(SwingDirection.allCases,id: \.self) { result($0) }
                if model.pointingState != .idle && model.pointingState != .done {
                    HStack {
                        Button("Redo this swing") { model.redoPointing() }
                        Button("Start over") { model.startPointingOver() }
                    }.controlSize(.small).disabled(!model.paired)
                }
            }.frame(maxWidth: .infinity,alignment: .leading)
        }
    }
    private var icon: String {
        if model.pointingState == .waiting || (model.pointingState == .measuring && !live) { return "applewatch" }
        if model.pointingState == .stopped { return "pause.circle" }
        switch gauge.snapshot.stage {
        case .ready, .moving: return model.pointingState == .measuring ? (model.pointingStep == .down ? "arrow.down.circle.fill" : "arrow.right.circle.fill") : "hand.raised.fill"
        default: return "hand.raised.fill"
        }
    }
    private func result(_ direction: SwingDirection) -> some View {
        HStack(spacing: 10) {
            if let swing = model.swings[direction] {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(mint)
                Text("\(direction.title): \(Int(swing.degrees.rounded()))°").monospacedDigit()
                Spacer()
                Button("Redo") { model.redoPointing(direction) }.controlSize(.small).disabled(!model.paired)
                    .accessibilityLabel("Redo the \(direction.title.lowercased()) swing")
            } else {
                Image(systemName: model.pointingStep == direction && model.pointingState == .measuring ? "circle.dotted" : "circle").foregroundStyle(.secondary)
                Text(direction.title).foregroundStyle(.secondary)
                Spacer()
            }
        }.font(.headline).frame(height: 24)
    }
}

/// Follows the measured arm rotation. The dot's distance from the middle is the same
/// angle that calibration stores; nothing here is a canned animation.
struct SwingDial: View {
    let snapshot: LiveGauge.Snapshot
    let direction: SwingDirection
    let active: Bool
    let done: Bool
    private var enough: Bool { snapshot.angles.total >= snapshot.target && !snapshot.opposite && !snapshot.offCourse }
    private var resting: Bool { snapshot.stage == .resting }
    private var color: Color { done || (active && (enough || snapshot.stage == .returning)) ? mint : .white }
    private var facing: Double { direction == .down ? 90 : 0 }
    private var caption: String {
        if done { return "Saved" }
        guard active else { return "Swing past \(Int(snapshot.target))°" }
        if resting { return snapshot.steady ? "steady, holding" : "moving, hold still" }
        if snapshot.stage == .returning { return "✓ enough, come back" }
        if snapshot.opposite { return "other way" }
        if snapshot.offCourse { return "not that way" }
        return "of \(Int(snapshot.target))°"
    }
    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width,geometry.size.height), middle = CGPoint(x: size/2,y: size/2)
            let edge = size/2-6, scale = edge/(snapshot.target*1.7), inner = snapshot.target*scale
            let raw = snapshot.angles.gauge, length = max(0.001,hypot(raw.x,raw.y)), shown = min(edge-12,length*scale)
            let marker = CGPoint(x: middle.x+raw.x/length*shown,y: middle.y+raw.y/length*shown)
            ZStack {
                Circle().fill(.white.opacity(0.04))
                Circle().stroke(.white.opacity(0.15),lineWidth: 1).padding(6)
                Circle().stroke(.white.opacity(0.18),style: .init(lineWidth: 1,dash: [3,5])).frame(width: inner*2,height: inner*2)
                // Target zone, on the side to swing toward.
                if !done { Path { p in
                    p.addArc(center: middle,radius: edge,startAngle: .degrees(facing-38),endAngle: .degrees(facing+38),clockwise: false)
                    p.addArc(center: middle,radius: inner,startAngle: .degrees(facing+38),endAngle: .degrees(facing-38),clockwise: true)
                    p.closeSubpath()
                }.fill(mint.opacity(active && !resting ? 0.35 : 0.16)) }
                if !done { Image(systemName: direction == .down ? "arrow.down" : "arrow.right").font(.system(size: 24,weight: .bold))
                    .foregroundStyle(mint)
                    .position(x: middle.x+(direction == .right ? (edge+inner)/2 : 0),y: middle.y+(direction == .down ? (edge+inner)/2 : 0)) }
                if active {
                    Circle().stroke(.white.opacity(0.2),lineWidth: 5).frame(width: 54,height: 54)
                    Circle().trim(from: 0,to: resting ? snapshot.hold : 1)
                        .stroke(mint,style: .init(lineWidth: 5,lineCap: .round)).rotationEffect(.degrees(-90)).frame(width: 54,height: 54)
                    Path { $0.move(to: middle); $0.addLine(to: marker) }.stroke(color.opacity(0.5),lineWidth: 3)
                    Circle().fill(color).frame(width: 24,height: 24)
                        .overlay { if enough { Image(systemName: "checkmark").font(.system(size: 12,weight: .black)).foregroundStyle(.black) } }
                        .position(marker)
                }
                VStack(spacing: 0) {
                    if done { Image(systemName: "checkmark.circle.fill").font(.system(size: 54)).foregroundStyle(mint) }
                    else if active {
                        Text("\(Int(snapshot.angles.total.rounded()))°").font(.system(size: 46,weight: .bold,design: .rounded)).monospacedDigit()
                    }
                    Text(caption).font(.callout.weight(.medium)).foregroundStyle(active || done ? color.opacity(0.9) : .secondary)
                    if active && resting { Text(String(format: "%.1f° wobble",snapshot.wobble)).font(.caption).monospacedDigit().foregroundStyle(.secondary) }
                }
                .padding(.horizontal,8).background(Color(red: 0.07,green: 0.09,blue: 0.1).opacity(0.6),in: RoundedRectangle(cornerRadius: 10))
                // Above the middle, clear of both the down and the right path.
                .position(x: middle.x,y: done ? middle.y : middle.y-edge*0.58)
            }.frame(width: size,height: size)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Arm movement")
        .accessibilityValue(done ? "Saved" : active ? "\(Int(snapshot.angles.total.rounded())) of \(Int(snapshot.target)) degrees, \(caption)" : "Not measuring")
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// Always says whether the Watch is being heard, in words first.
struct SignalChip: View {
    @ObservedObject var gauge: LiveGauge
    var connected = true
    private var look: (String,String,Color) {
        if !connected { return ("Watch not connected","applewatch.slash",.orange) }
        switch gauge.signal {
        case .live: return ("Watch live","dot.radiowaves.left.and.right",mint)
        case .patchy: return ("Signal patchy","exclamationmark.triangle.fill",.yellow)
        case .asleep: return ("Watch asleep","moon.zzz.fill",.orange)
        }
    }
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: look.1); Text(look.0)
            if connected, gauge.rate > 0 { Text("\(gauge.rate) fps").font(.caption2).monospacedDigit().opacity(0.75) }
        }.font(.caption.weight(.semibold)).foregroundStyle(look.2)
            .padding(.horizontal,10).padding(.vertical,5).background(look.2.opacity(0.13),in: Capsule())
            .accessibilityElement(children: .ignore).accessibilityLabel(look.0)
    }
}
