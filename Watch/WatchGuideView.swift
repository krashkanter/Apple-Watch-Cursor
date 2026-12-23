import SwiftUI
import AppleWatchCursorCore

private let accent = Color(red: 0.54, green: 0.94, blue: 0.78)

/// What the wrist needs to see at a glance. Degrees come from the Watch's own sensors.
struct GuideDisplay: Equatable {
    var guide = GuideState()
    var degrees = 0.0
    var hold = 0.0
    var steady = false
    var opposite = false
    var offCourse = false
    init(guide: GuideState = .init()) { self.guide = guide }
    mutating func update(from detector: SwingDetector) {
        degrees = detector.angles.total; hold = detector.holdProgress; steady = detector.isSteady; opposite = detector.isOpposite && detector.stage == .moving
        offCourse = detector.isOffCourse
    }
    var target: Double { Double(max(5,guide.target)) }
    var isDone: Bool { guide.phase == .done }
    var isResting: Bool { guide.phase == .rest || guide.phase == .retry }
    var isEnough: Bool { isDone || guide.phase == .back || (guide.phase == .go && degrees >= target && !opposite && !offCourse) }
    var ring: Double { isEnough ? 1 : isResting ? hold : opposite || offCourse ? 0 : min(1,degrees/target) }
    var title: String {
        if isDone { return "All done" }
        if guide.phase == .back { return "Come back" }
        if isResting { return guide.phase == .retry ? "Try again" : "Hold still" }
        return isEnough ? "Come back" : guide.direction?.instruction ?? "Swing"
    }
    var icon: String {
        if isEnough { return "checkmark" }
        if isResting { return "hand.raised.fill" }
        return guide.step == .down ? "arrow.down" : "arrow.right"
    }
    var hint: String {
        if isDone { return "Look at your Mac" }
        if isEnough { return "Got it" }
        if isResting {
            let next = guide.direction?.title.lowercased() ?? "swing"
            return steady ? "Next: \(next)" : "Rest your arm. Next: \(next)"
        }
        if opposite { return "Other way: \(guide.direction?.title.lowercased() ?? "swing")" }
        if offCourse { return "Not that way. \(guide.direction?.instruction ?? "Swing") straight" }
        return "of \(Int(target))°, then back"
    }
}

/// Fits one screen on every size: no scrolling while the arm is moving.
struct WatchSwingView: View {
    let display: GuideDisplay
    let cancel: () -> Void
    var body: some View {
        GeometryReader { g in
            let ring = min(g.size.width*0.62,g.size.height*0.52)
            VStack(spacing: 3) {
                Label(display.title,systemImage: display.icon)
                    .font(.system(.title3,design: .rounded).weight(.bold)).lineLimit(1).minimumScaleFactor(0.6)
                    .foregroundStyle(display.isEnough ? accent : .white)
                ZStack {
                    Circle().stroke(.white.opacity(0.2),lineWidth: 9)
                    Circle().trim(from: 0,to: display.ring).stroke(display.isEnough || display.isResting ? accent : .white,style: .init(lineWidth: 9,lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    if display.isDone { Image(systemName: "checkmark").font(.system(size: ring*0.4,weight: .bold)).foregroundStyle(accent) }
                    else {
                        Text("\(Int(display.degrees.rounded()))°").font(.system(size: ring*0.36,weight: .bold,design: .rounded)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.5).foregroundStyle(display.isEnough ? accent : .white)
                    }
                }.frame(width: ring,height: ring).padding(5)
                Text(display.hint).font(.footnote).lineLimit(2).minimumScaleFactor(0.7).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85))
                Spacer(minLength: 0)
                if !display.isDone { Button("Stop",action: cancel).font(.footnote).buttonStyle(.plain).foregroundStyle(.orange).padding(.horizontal,18).padding(.vertical,4) }
            }.frame(width: g.size.width,height: g.size.height)
        }
        // Everything must stay on one screen, so very large text stops growing here.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(display.title). \(display.hint)")
        .accessibilityValue("\(Int(display.degrees.rounded())) degrees")
    }
}

struct WatchTapView: View {
    let progress: TapProgress
    let level: Double // 1 is the needed strength.
    let cancel: () -> Void
    private var title: String {
        switch progress.outcome {
        case .holdStill, .tooEarly: return "Hold still"
        case .tryOne: return "Try one tap"
        case .doubleReady: return "Double-tap"
        default: return "\(progress.count) of \(progress.goal)"+(progress.isDoubleStep ? " doubles" : "")
        }
    }
    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(.title2,design: .rounded).weight(.bold)).lineLimit(1).minimumScaleFactor(0.6).foregroundStyle(accent)
            HStack(spacing: 4) {
                ForEach(0..<progress.goal,id: \.self) { i in
                    Image(systemName: i < progress.count ? "checkmark.circle.fill" : "circle").font(.system(size: 15)).foregroundStyle(i < progress.count ? accent : .white.opacity(0.5))
                }
            }.accessibilityHidden(true)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18))
                    Capsule().fill(level >= 1 && !progress.isTooHard ? accent : .orange).frame(width: min(g.size.width,max(0,level*g.size.width/2)))
                    Rectangle().fill(.white).frame(width: 2).offset(x: g.size.width/2-1)
                }
            }.frame(height: 12).accessibilityLabel("Tap strength")
            Text(progress.advice).font(.footnote).multilineTextAlignment(.center).lineLimit(4).minimumScaleFactor(0.7)
                .foregroundStyle(progress.isProblem ? .orange : .white).frame(maxHeight: .infinity)
            Button("Stop",action: cancel).font(.footnote).buttonStyle(.plain).foregroundStyle(.orange).padding(.horizontal,18).padding(.vertical,4)
        }.padding(.horizontal,4).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}
