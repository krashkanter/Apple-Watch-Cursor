import SwiftUI

private let accent = Color(red: 0.54, green: 0.94, blue: 0.78)

struct WatchContentView: View {
    @ObservedObject var model: WatchPilotModel
    @State private var showConnect = false
    @State private var showCalibration = false
    var body: some View {
        Group {
            if model.mode == .axes { WatchGuideScreen(model: model,gauge: model.gauge) }
            else if model.isRecording && !showCalibration { WatchGuideScreen(model: model,gauge: model.gauge) }
            else { home }
        }
        .onChange(of: model.mode) { _, mode in
            if mode == .axes || mode == .recording { showConnect = false; showCalibration = false }
        }
        .sheet(isPresented: $showConnect) { WatchConnectionView(model: model) }
        .sheet(isPresented: $showCalibration) { WatchCalibrationView(model: model) }
    }
    private var home: some View {
        ScrollView {
            VStack(spacing: 10) {
                HStack {
                    Text("APPLE-WATCH-CURSOR").font(.system(size: 11, weight: .bold, design: .monospaced)).tracking(1).lineLimit(1).minimumScaleFactor(0.6)
                    Spacer()
                    Circle().fill(model.link.isPaired ? accent : .gray).frame(width: 6, height: 6)
                }.foregroundStyle(accent)
                Image(systemName: model.isRunning ? "scope" : "hand.pinch")
                    .font(.system(size: 32, weight: .light)).foregroundStyle(accent).padding(.vertical, 2)
                Text(model.mode == .recentering ? "Hold still" : model.isRunning ? (model.link.hostEnabled ? "Mouse ON" : "Mouse standby") : "Wrist, meet Mac.")
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                Text(model.message).font(.caption2).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)

                if model.isRunning {
                    Button(action: model.recenter) { Label("Recenter", systemImage: "scope").frame(maxWidth: .infinity) }
                        .tint(accent).foregroundStyle(.black).buttonStyle(.borderedProminent)
                    Button("Pause", role: .destructive) { model.pauseByWearer() }
                    Text(model.link.hostEnabled ? "Tap twice to turn it off" : "Tap twice to turn it on")
                        .font(.caption2).foregroundStyle(accent)
                } else {
                    Text(model.link.state).font(.caption2).foregroundStyle(accent)
                    Button("Get ready") { model.startPointing() }
                        .buttonStyle(.borderedProminent).tint(accent).foregroundStyle(.black).disabled(!model.canStart)
                    if model.shouldRedoTaps {
                        Text("Double tap works better now. Redo taps once to teach it yours.")
                            .font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center).fixedSize(horizontal: false,vertical: true)
                    }
                    Button(model.profile == nil ? "Teach my tap" : "Redo taps") {
                        showCalibration = true
                    }
                    Button(model.link.isPaired ? "Connection" : "Connect to Mac") { showConnect = true }
                }
            }.padding(.horizontal, 3)
        }
    }
}

private struct WatchConnectionView: View {
    @ObservedObject var model: WatchPilotModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Connect to Mac").font(.headline)
                Text("Your Mac is found automatically. Click Trust this Watch on Mac once. Future connections are automatic.")
                    .font(.caption2).foregroundStyle(.secondary)
                Button(model.link.isScanning ? "Searching…" : "Find Mac") { model.link.scan() }
                    .disabled(model.link.isScanning || model.link.isPaired)
                Text(model.link.state).font(.caption2).foregroundStyle(accent)
                ForEach(model.link.hosts, id: \.identifier) { host in
                    Button(host.name ?? "Apple-Watch-Cursor Mac") { model.link.connect(host) }
                        .disabled(model.link.isPaired)
                }
                if model.link.isPaired { Button("Done") { dismiss() }; Button("Disconnect") { model.link.disconnect() } }
                Divider()
                Text("\(model.wrist.name) · \(model.device)").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

/// Setup screens the Mac can also start.
private struct WatchGuideScreen: View {
    @ObservedObject var model: WatchPilotModel
    @ObservedObject var gauge: WatchGauge
    var body: some View {
        if model.mode == .axes { WatchSwingView(display: gauge.swing) { model.pauseByWearer() } }
        else { WatchTapView(progress: gauge.taps,level: gauge.tapLevel,cancel: model.cancelTaps) }
    }
}

private struct WatchCalibrationView: View {
    @ObservedObject var model: WatchPilotModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Text("Teach my tap").font(.headline)
                Image(systemName: "hand.pinch").font(.largeTitle).foregroundStyle(accent).accessibilityHidden(true)
                Text("Snug band, \(model.wrist.isRight ? "right" : "left") hand resting. Hold still, then tap index finger on thumb: one to practice, then six single taps. After that, four double taps at your normal speed.")
                    .font(.footnote).multilineTextAlignment(.center)
                Button("Start") { dismiss(); model.beginCalibration() }.buttonStyle(.borderedProminent).tint(accent).foregroundStyle(.black)
                if model.calibrationIssue { Text(model.message).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center) }
            }
        }
    }
}
