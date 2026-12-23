import SwiftUI
import AppleWatchCursorCore

private let mint = Color(red: 0.54, green: 0.94, blue: 0.78)

/// First-run setup. Every page has one main button, and says what it is waiting for.
struct SetupView: View {
    @ObservedObject var model: MacPilotModel
    var body: some View {
        VStack(spacing: 22) {
            HStack(spacing: 0) {
                ForEach(MacPilotModel.SetupPage.allCases,id: \.self) { page in
                    let current = page == model.setupPage, passed = page.rawValue < model.setupPage.rawValue
                    HStack(spacing: 6) {
                        Image(systemName: passed ? "checkmark.circle.fill" : "\(page.rawValue+1).circle\(current ? ".fill" : "")")
                        Text(page.title).fontWeight(current ? .bold : .regular)
                    }.font(.callout).foregroundStyle(current || passed ? mint : .secondary)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Step \(page.rawValue+1) of 5, \(page.title)\(current ? ", current" : passed ? ", done" : "")")
                    if page != .live { Rectangle().fill(.white.opacity(0.15)).frame(height: 1).padding(.horizontal,8) }
                }
            }
            HStack {
                SignalChip(gauge: model.gauge,connected: model.paired)
                if model.paired, let watch = model.watch {
                    Label(watch.wrist.name,systemImage: "applewatch").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if watch.dimmed { Text(watch.staysAwake ? "Screen dimmed, still sensing" : "Screen dimmed").font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
            }
            Group {
                switch model.setupPage {
                case .connect: ConnectPage(model: model)
                case .taps: TapsPage(model: model)
                case .pointing: AxisCalibrationView(model: model,gauge: model.gauge)
                case .tryIt: TryItPage(model: model,gauge: model.gauge)
                case .live: LivePage(model: model)
                }
            }.frame(maxWidth: .infinity,maxHeight: .infinity)
            HStack(spacing: 12) {
                Button("Cancel") { model.showSetup = false }.keyboardShortcut(.cancelAction)
                Spacer()
                secondary
                primary.buttonStyle(MintButtonStyle()).keyboardShortcut(.defaultAction)
            }.controlSize(.large)
        }.padding(28).frame(width: 760,height: 580).background(Color(red: 0.06,green: 0.08,blue: 0.09)).preferredColorScheme(.dark)
    }
    @ViewBuilder private var secondary: some View {
        switch model.setupPage {
        case .connect: EmptyView()
        case .taps:
            if model.tapsRunning { EmptyView() }
            else if model.shouldRedoTaps { Button("Keep current") { model.showPage(.pointing) } }
            else if model.tapsReady == true { Button("Redo taps") { model.beginTaps() } }
        case .pointing: if model.hasAxisCalibration && model.pointingState == .idle { Button("Keep current") { model.showPage(.tryIt) } }
        case .tryIt: Button("Redo pointing") { model.showPage(.pointing) }
        case .live: Button("Finish without starting") { model.showSetup = false }
        }
    }
    @ViewBuilder private var primary: some View {
        switch model.setupPage {
        case .connect:
            if model.approvalPending { Button("Trust this Watch") { model.trustPendingWatch() } }
            else if !model.advertising && !model.paired { Button("Start Bluetooth") { model.start() } }
            else { Button("Continue") { model.showPage(.taps) }.disabled(!model.paired) }
        case .taps:
            if model.tapsRunning { Button("Listening…") {}.disabled(true) }
            else if model.shouldRedoTaps { Button("Redo taps") { model.beginTaps() }.disabled(!model.paired) }
            else if model.tapsReady != false { Button("Continue") { model.showPage(.pointing) }.disabled(!model.paired) }
            else { Button(model.tapProgress?.outcome == .stopped ? "Start again" : "Start") { model.beginTaps() }.disabled(!model.paired) }
        case .pointing:
            switch model.pointingState {
            case .idle: Button("Start") { model.beginPointing() }.disabled(!model.paired)
            case .waiting, .measuring: Button("Try it") {}.disabled(true)
            case .stopped: Button("Continue") { model.resumePointing() }.disabled(!model.paired)
            case .done: Button("Try it") { model.showPage(.tryIt) }
            }
        case .tryIt: Button("Continue") { model.showPage(.live) }
        case .live:
            if model.permission { Button("Start controlling my Mac") { model.goLive() }.disabled(!model.paired) }
            else { Button("Allow Accessibility…") { model.requestPermission() } }
        }
    }
}

/// Keeps its color when the window is in the background, where the system style turns
/// gray and black text on it can't be read.
struct MintButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.semibold).padding(.horizontal,16).padding(.vertical,7)
            .foregroundStyle(isEnabled ? .black : .white.opacity(0.6))
            .background(isEnabled ? mint.opacity(configuration.isPressed ? 0.7 : 1) : .white.opacity(0.1),in: Capsule())
    }
}

private struct PageText: View {
    let icon: String, title: String, detail: String
    var good = false
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 50)).foregroundStyle(good ? mint : .white.opacity(0.9)).accessibilityHidden(true)
            Text(title).font(.system(size: 28,weight: .bold,design: .rounded)).foregroundStyle(good ? mint : .white)
            Text(detail).font(.title3).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center)
                .fixedSize(horizontal: false,vertical: true).frame(maxWidth: 520)
        }.accessibilityElement(children: .combine)
    }
}

private struct ConnectPage: View {
    @ObservedObject var model: MacPilotModel
    var body: some View {
        if model.paired {
            PageText(icon: "checkmark.circle.fill",title: "Watch connected",
                     detail: model.watch.map { "\($0.wrist.name). Setup takes about a minute. Keep the band snug." } ?? "Setup takes about a minute. Keep the band snug.",good: true)
        } else if model.approvalPending {
            PageText(icon: "applewatch.radiowaves.left.and.right",title: "Is this your Watch?",detail: "Your Watch found this Mac. Trust it once, and it connects by itself from now on.")
        } else {
            PageText(icon: "applewatch",title: "Open the app on your Watch",
                     detail: model.advertising ? "Open Apple-Watch-Cursor on your Watch. It finds this Mac by itself." : model.bluetooth+".")
        }
    }
}

private struct TapsPage: View {
    @ObservedObject var model: MacPilotModel
    var body: some View {
        if let taps = model.tapProgress, taps.outcome != .stopped {
            VStack(spacing: 20) {
                Label(taps.advice,systemImage: taps.isGood ? "checkmark.circle.fill" : taps.isProblem ? "exclamationmark.circle.fill" : "hand.pinch")
                    .font(.system(size: 24,weight: .bold,design: .rounded)).multilineTextAlignment(.center)
                    .foregroundStyle(taps.isProblem ? .orange : taps.outcome == .done ? mint : .white)
                    .fixedSize(horizontal: false,vertical: true).frame(minHeight: 60)
                HStack(spacing: 12) {
                    ForEach(0..<taps.goal,id: \.self) { i in
                        Image(systemName: i < taps.count ? "checkmark.circle.fill" : "circle").font(.system(size: 30)).foregroundStyle(i < taps.count ? mint : .secondary)
                    }
                }.accessibilityElement(children: .ignore).accessibilityLabel("\(taps.count) of \(taps.goal) \(taps.isDoubleStep ? "double taps" : "taps") learned")
                StrengthBar(taps: taps).frame(width: 420)
                Text("Follow along here or on your Watch. Take your time: there's no beat to keep.").font(.callout).foregroundStyle(.secondary)
            }
        } else if model.shouldRedoTaps {
            PageText(icon: "hand.pinch",title: "Redo taps",
                     detail: "Double tap can now learn your own speed. Click Redo taps and keep your hand still: one practice tap, six single taps, then four double taps at your normal speed. Your current taps stay until the new ones are finished, and pointing isn't changed.")
        } else if model.tapsReady == true {
            PageText(icon: "checkmark.circle.fill",title: "Your taps are learned",detail: "Tap your index finger on your thumb to click, twice to turn the mouse on or off. You can redo this any time.",good: true)
        } else if model.tapsReady == nil {
            PageText(icon: "hand.pinch",title: "Teach it your tap",detail: "On your Watch, choose Teach my tap. When it's done, click Continue.")
        } else {
            PageText(icon: "hand.pinch",title: model.tapProgress == nil ? "Teach it your tap" : "Stopped",
                     detail: "Rest your \(model.wristName.replacingOccurrences(of: " wrist",with: "")) hand. After a short hold, tap your index finger on your thumb: once to practice, six single taps, then four double taps at your normal speed.")
        }
    }
}

struct StrengthBar: View {
    let taps: TapProgress
    private var strength: Double { taps.strength } // 1 is the needed level.
    var body: some View {
        VStack(alignment: .leading,spacing: 6) {
            GeometryReader { g in
                let need = g.size.width/2
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.1)).frame(height: 14)
                    Capsule().fill(taps.isStrengthGood ? mint : .orange).frame(width: min(g.size.width,max(0,strength*need)),height: 14)
                    Rectangle().fill(.white).frame(width: 2,height: 24).offset(x: need-1)
                }
            }.frame(height: 24)
            HStack {
                Text("Last tap: \(taps.strengthText)")
                Spacer(); Text("line = needed")
            }.font(.caption).foregroundStyle(.secondary)
        }.accessibilityElement(children: .ignore).accessibilityLabel("Tap strength")
            .accessibilityValue(taps.strengthText)
    }
}

private struct TryItPage: View {
    @ObservedObject var model: MacPilotModel
    @ObservedObject var gauge: LiveGauge
    private var receiving: Bool { gauge.signal != .asleep }
    var body: some View {
        HStack(spacing: 26) {
            GeometryReader { g in
                let place = { (o: PointerOffset) in CGPoint(x: 24+(o.x+1)/2*(g.size.width-48),y: 24+(o.y+1)/2*(g.size.height-48)) }
                ZStack {
                    RoundedRectangle(cornerRadius: 18).fill(.white.opacity(0.05))
                    Image(systemName: "plus").foregroundStyle(.white.opacity(0.3))
                    ForEach(0..<TargetPractice.targets.count,id: \.self) { i in
                        let hit = i < model.practice.hits, next = i == model.practice.hits
                        ZStack {
                            Circle().stroke(hit ? mint : .white.opacity(next ? 0.9 : 0.2),lineWidth: next ? 3 : 1)
                            if next { Circle().trim(from: 0,to: model.practice.progress).stroke(mint,lineWidth: 6).rotationEffect(.degrees(-90)) }
                            if hit { Image(systemName: "checkmark").font(.title2.bold()).foregroundStyle(mint) } else { Text("\(i+1)").foregroundStyle(.white.opacity(next ? 0.9 : 0.4)) }
                        }.frame(width: 60,height: 60).position(place(TargetPractice.targets[i]))
                    }
                    Circle().fill(mint).frame(width: 18,height: 18).overlay(Circle().stroke(.black.opacity(0.5),lineWidth: 2)).position(place(model.offset))
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel("Practice area").accessibilityValue("\(model.practice.hits) of 4 targets reached")
            VStack(alignment: .leading,spacing: 14) {
                Text(title).font(.system(size: 24,weight: .bold,design: .rounded)).foregroundStyle(model.practice.finishedAt != nil ? mint : .white)
                Text(detail).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal: false,vertical: true)
                Divider()
                check(model.practice.finishedAt != nil,"Targets: \(model.practice.hits) of 4"+(model.practice.seconds.map { String(format: " in %.1f s",$0) } ?? ""))
                check(model.practiceTaps > 0,model.practiceTaps > 0 ? "Finger tap works (\(model.practiceTaps))" : "Tap finger to thumb once")
                check(model.practiceDoubleTap,model.practiceDoubleTap ? "Double tap works" : "Tap twice quickly (this will turn the mouse on and off)")
                Divider()
                Button("Center the dot here") { model.recenterHere() }
                Button("Start again") { model.restartPractice() }
                Toggle("Reverse left/right",isOn: $model.flipHorizontal)
                Toggle("Reverse up/down",isOn: $model.flipVertical)
            }.controlSize(.small).toggleStyle(.checkbox).frame(width: 250,alignment: .leading)
        }
    }
    private var title: String { !receiving ? "Hold still for a second" : model.practice.finishedAt != nil ? "You've got it" : "Move the dot to \(model.practice.hits+1)" }
    private var detail: String {
        if !receiving { return "The dot appears once your arm is still. If it doesn't, raise your wrist and check that the app is open." }
        return model.practice.finishedAt != nil ? "This is a practice dot. Your real cursor hasn't moved." : "Rest on each circle until it fills. Your real cursor isn't moving."
    }
    private func check(_ done: Bool,_ text: String) -> some View {
        Label(text,systemImage: done ? "checkmark.circle.fill" : "circle").font(.callout).foregroundStyle(done ? mint : .secondary)
            .fixedSize(horizontal: false,vertical: true)
    }
}

private struct LivePage: View {
    @ObservedObject var model: MacPilotModel
    var body: some View {
        VStack(spacing: 22) {
            if model.permission {
                PageText(icon: "cursorarrow.motionlines",title: "Ready to go live",detail: "Your arm will move the real cursor on your main display.")
            } else {
                PageText(icon: "lock.shield",title: "One permission left",detail: "macOS needs you to allow Accessibility so this app can move and click the cursor.")
            }
            VStack(alignment: .leading,spacing: 10) {
                Label("One tap clicks.",systemImage: "hand.pinch")
                Label("Two quick taps turn the mouse on or off.",systemImage: "hand.pinch.fill")
                Label("Pause any time from the menu bar, or press Escape in this window.",systemImage: "pause.circle")
            }.font(.title3)
            if !model.event.isEmpty, !model.permission || !model.paired || model.event.contains("Watch") { Text(model.event).foregroundStyle(.orange) }
        }
    }
}
