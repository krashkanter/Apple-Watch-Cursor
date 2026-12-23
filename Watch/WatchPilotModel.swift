import Foundation
import Combine
import CoreMotion
import WatchKit
import AppleWatchCursorCore

/// Setup feedback measured on this Watch. Separate from the main model and refreshed at
/// about 20 Hz, so the screen never lags behind Bluetooth or slows the sensors.
@MainActor
final class WatchGauge: ObservableObject {
    @Published fileprivate(set) var swing = GuideDisplay()
    @Published fileprivate(set) var taps = TapProgress()
    @Published fileprivate(set) var tapLevel = 0.0
}

@MainActor
final class WatchPilotModel: ObservableObject {
    enum Mode: Equatable { case paused, recording, pointing, recentering, axes }
    let link = WatchLink()
    @Published private(set) var mode: Mode = .paused
    @Published private(set) var message = "Connect to your Mac"
    @Published private(set) var calibrationCount = 0
    @Published private(set) var profile: TapProfile?
    @Published private(set) var tapCount = 0
    @Published private(set) var sensorRate = 0
    @Published private(set) var device = "Apple Watch"
    @Published private(set) var wrist = WristSetup()
    @Published private(set) var calibrationIssue = false
    let gauge = WatchGauge()
    private let runtime = WatchRuntime()
    private var tapSession = GuidedTapSession()
    private var swingDetector = SwingDetector(direction: .down)
    private var lastGuide = GuideState()
    /// After a reconnect the last guide may come from an earlier launch of the Mac app.
    private var guideIsStale = true
    private var lastGaugeUpdate = 0.0
    private var lastReport: WatchReport?
    private var dimmed = false
    private var inBackground = false
    private var resumeWhenActive = false
    private var awake = StayAwakePolicy()
    private var idleCheck: Task<Void, Never>?
    private let motion = CMMotionManager()
    private var mapper = PointerMapper()
    private var interpreter = TapInterpreter(calibration: nil)
    private var pendingClickTarget: PointerPose?
    private var lastGestureSample: Double?
    private var latest: MotionSample?
    private var centering = CenteringGate(start: 0,hasDeadline: false)
    private var stayedOff = false
    private var startedAt = 0.0
    private var freezeUntil = 0.0
    private var lastSend = 0.0
    private var sampleTimes: [Double] = []
    private var lastTelemetry = 0.0
    private var pendingMoves: [(time: Double, offset: PointerOffset, orientation: Quaternion?)] = []
    private var lastStableOffset = PointerOffset.zero
    private var lastStableOrientation: Quaternion?
    private var cancellables = Set<AnyCancellable>()
    private var calibrationTimeout: Task<Void, Never>?
    private var recordingSamples: [MotionSample] = []
    private let calibrationKey = "Apple-Watch-Cursor.guidedTapCalibration.v1"
    private var calibration: TapCalibration?
    private let tuningKey = "Apple-Watch-Cursor.tapTuning.v1"
    /// Set with the sliders on the Mac. Nil means the learned times.
    private var tuning: TapTuning?
    /// A learned double tap always goes through the tuning, so its own values are the starting point.
    private var effectiveTuning: TapTuning? { tuning ?? (calibration?.double == nil ? nil : TapTuning(learned: calibration)) }
    private var tuningReported = false
    /// Taps saved by an earlier version keep working, but don't know this wearer's double tap.
    var shouldRedoTaps: Bool { calibration != nil && effectiveTuning == nil }

    init() {
        if let data = UserDefaults.standard.data(forKey: calibrationKey),
           let saved = try? JSONDecoder().decode(TapCalibration.self, from: data), saved.isValid {
            profile = saved.profile; calibration = saved
        }
        // Display the actual hardware identifier even when its marketing name isn't in a lookup table.
        var system = utsname(); uname(&system)
        let machineCapacity = MemoryLayout.size(ofValue: system.machine)
        device = withUnsafePointer(to: &system.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: machineCapacity) { String(cString: $0) }
        }
        if let data = UserDefaults.standard.data(forKey: tuningKey) { tuning = try? JSONDecoder().decode(TapTuning.self,from: data) }
        readWrist()
        runtime.onChange = { [weak self] event in
            guard let self else { return }
            self.link.recordLifecycle(event); self.sendReport()
            if event == "runtime.willExpire" { self.message = "One hour is up. Raise your wrist to keep going." }
            // Without the session a hidden app is suspended, so stop cleanly instead of freezing.
            if self.inBackground, !self.runtime.isRunning { self.suspend() }
        }
        link.onDisconnect = { [weak self] in
            guard let self else { return }
            // Also while paused: an open setup page may be what is holding the session.
            self.guideIsStale = true; self.lastReport = nil; self.tuningReported = false; self.updateRuntime()
            guard self.isRunning else { return }
            self.pause(send: false); self.message = "Connection lost. Reconnecting automatically."
        }
        link.onStall = { [weak self] in
            guard let self, self.isRunning else { return }
            self.pause(); self.message = "Connection is slow. Turn the mouse on again when it's back."
        }
        link.onAxisCalibrationRequest = { [weak self] request in
            guard let self else { return }
            if request == 0 {
                if self.mode == .axes { self.pause(send: false) }
            } else {
                guard self.link.supportsOrientation else { self.message = "Update Apple-Watch-Cursor on your Mac"; return }
                self.pause(send: false)
                self.awake.start(at: self.now)
                self.mode = .axes; self.message = "Follow along here or on your Mac"
                self.restartSwing(self.link.guide ?? .init(step: .down,target: UInt8(PointingSession.normalTarget)))
                self.startSensors()
                if self.mode == .axes { self.link.send(.axisCalibrationReady, x: Double(request)/255) }
            }
        }
        link.onGestureArmRequested = { [weak self] armed in
            guard let self else { return }
            if armed, self.mode == .paused, self.canStart { self.startPointing() }
            else if !armed, self.mode == .pointing || self.mode == .recentering { self.pause(send: false) }
        }
        link.onMouseModeChanged = { [weak self] enabled in
            guard let self else { return }
            self.interpreter.cancelPending(); self.pendingClickTarget = nil
            if enabled, self.isRunning, self.mode != .axes { self.recenter() }
            self.awake.progress(at: self.now); self.updateRuntime()
        }
        link.onTuning = { [weak self] in self?.tune($0) }
        link.onGuide = { [weak self] in self?.follow($0) }
        link.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &cancellables)
        // An in-place upgrade can learn from the user's already recorded six cues.
        // No personal threshold or raw recording is embedded in the application binary.
        if profile == nil {
            struct SavedRecording: Decodable { let reason: String; let cueTimes: [Double]; let samples: [MotionSample] }
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("tap-guided-recording.json")
            if let data = try? Data(contentsOf: url), let recording = try? JSONDecoder().decode(SavedRecording.self, from: data),
               recording.reason == "complete", let calibration = GuidedTapTrainer.train(samples: recording.samples, cueTimes: recording.cueTimes) {
                applyCalibration(calibration); message = "Learned from your earlier recording"
            }
        }
    }

    private var now: Double { ProcessInfo.processInfo.systemUptime }
    var isRecording: Bool { mode == .recording }
    var isRunning: Bool { mode == .pointing || mode == .recentering || mode == .axes }
    var canStart: Bool { profile != nil && link.isPaired && link.supportsOrientation }

    func beginCalibration() {
        pause()
        recordingSamples = []; tapSession = GuidedTapSession(); calibrationCount = 0; calibrationIssue = false
        gauge.taps = tapSession.progress; gauge.tapLevel = 0
        awake.start(at: now)
        mode = .recording; message = "Hold your hand still"
        // The start buzz must fade before the sensors listen: vibration looks like a tap.
        haptic(.start)
        updateRuntime(); sendTaps(tapSession.progress)
        calibrationTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled, let self, self.isRecording else { return }
            self.startSensors()
        }
    }

    func cancelTaps() {
        guard isRecording else { return }
        // Tell the Mac, or it keeps listening for taps that will never come.
        sendTaps(.init(outcome: .stopped,count: tapSession.progress.count))
        awake.stopByWearer(); pause(reason: "cancelled"); standBySoon()
    }

    /// Pause or Stop pressed on this Watch. It also lets the runtime session end while the
    /// Mac still has setup open.
    func pauseByWearer() { awake.stopByWearer(); pause() }

    private func readWrist() {
        let device = WKInterfaceDevice.current()
        wrist = .init(isRight: device.wristLocation == .right,crownOnLeft: device.crownOrientation == .left)
    }

    /// Never vibrate while finger taps are being recorded or listened for.
    private func haptic(_ type: WKHapticType) {
        guard mode != .pointing, mode != .recentering, !(isRecording && motion.isAccelerometerActive) else { return }
        WKInterfaceDevice.current().play(type)
    }

    /// After setup, go back to listening for the double tap once any buzz has faded.
    private func standBySoon() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.link.gesturesArmed, self.mode == .paused, self.canStart else { return }
            self.startPointing()
        }
    }

    /// Pointing at a Mac turns the wrist away, so the display dims within seconds even in
    /// standby, and a session can't be started after that. Keep one for ten idle minutes,
    /// then save the battery until the Watch is raised again.
    private var awakeUse: StayAwakePolicy.Use {
        if isRunning, link.hostEnabled { return .live }
        if mode == .axes || isRecording { return .measuring }
        let step = link.guide?.step ?? .none
        if step == .between || step == .tryIt { return .setupPage }
        return isRunning ? .standby : .none
    }

    private func updateRuntime() {
        idleCheck?.cancel(); idleCheck = nil
        let left = awake.remaining(for: awakeUse,now: now)
        runtime.update(wanted: left != 0)
        guard let left, left > 0 else { return }
        // Nothing else may happen for ten minutes, so look again when the time is up.
        idleCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((left+0.5)*1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.updateRuntime()
        }
    }

    private func tune(_ request: TuningRequest) {
        if case .set(let value) = request {
            tuning = value
            if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data,forKey: tuningKey) }
        } else { clearTuning() }
        interpreter.tune(effectiveTuning); pendingClickTarget = nil
        link.recordTap("tuning",effectiveTuning.map { String(format: "single=%.2f window=%.2f",$0.single,$0.window) } ?? "learned")
        sendReport()
    }
    private func clearTuning() { tuning = nil; UserDefaults.standard.removeObject(forKey: tuningKey); tuningReported = false }

    private func sendReport() {
        guard link.isPaired, link.guide != nil else { lastReport = nil; tuningReported = false; return }
        if !tuningReported {
            tuningReported = true
            let now = effectiveTuning ?? TapTuning(learned: calibration)
            link.send(.tapTuning,x: now.payload.x,y: now.payload.y)
        }
        let report = WatchReport(wrist: wrist,tapsReady: profile != nil,staysAwake: runtime.isRunning,dimmed: dimmed,doubleReady: effectiveTuning != nil)
        guard report != lastReport else { return }
        lastReport = report; link.send(.watchReport,x: report.payload.x,y: report.payload.y)
    }

    private func sendTaps(_ progress: TapProgress) {
        guard link.guide != nil else { return }
        link.send(.tapProgress,x: progress.payload.x,y: progress.payload.y)
    }

    private func restartSwing(_ guide: GuideState) {
        swingDetector = SwingDetector(direction: guide.direction ?? .down,target: Double(max(5,guide.target)),wrist: wrist,strict: false)
        gauge.swing = GuideDisplay(guide: guide)
    }

    /// The Mac decides what counts; this Watch only shows it and buzzes.
    private func follow(_ guide: GuideState) {
        let old = lastGuide, startsTaps = guide.startsTaps(after: guideIsStale ? nil : old)
        lastGuide = guide; guideIsStale = false
        if guide.isProgress(since: old) { awake.progress(at: now) }
        sendReport()
        if guide.step == .taps {
            if startsTaps { beginCalibration() }
        } else if old.step == .taps, isRecording { pause(reason: "macStopped"); standBySoon() }
        if mode == .axes {
            if guide.step != old.step || guide.attempt != old.attempt { restartSwing(guide) }
            gauge.swing.guide = guide
            if guide.phase == .go { swingDetector.acceptHold() }
            switch guide.phase {
            case .go where old.phase != .go: haptic(.start)
            case .back where old.phase != .back: haptic(.success)
            case .retry where old.phase != .retry || old.attempt != guide.attempt: haptic(.retry)
            case .done where old.phase != .done: haptic(.success)
            default: break
            }
        }
        updateRuntime()
    }

    func startPointing() {
        guard canStart else { message = profile == nil ? "Teach it your tap first" : !link.supportsOrientation ? "Update Apple-Watch-Cursor on your Mac" : "Connect your Mac first"; return }
        mode = .recentering; message = "Hold your hand comfortably still"
        awake.start(at: now); stayedOff = false
        startSensors(); centering = CenteringGate(start: now,hasDeadline: link.hostEnabled)
        updateRuntime()
    }

    /// The screen button is for recentering, never for substituting a finger click.
    func recenter() {
        guard isRunning, mode != .axes else { return }
        mode = .recentering; centering = CenteringGate(start: now,hasDeadline: link.hostEnabled); stayedOff = false
        interpreter.suppress(until: now+1); interpreter.resetGestures(); pendingClickTarget = nil
        mapper.reset(); pendingMoves = []
        message = "Hold still to recenter…"
    }

    func pause(send: Bool = true, reason: String = "paused") {
        link.recordLifecycle("input.pause.\(reason)")
        calibrationTimeout?.cancel(); calibrationTimeout = nil
        interpreter.resetGestures(); pendingClickTarget = nil; lastGestureSample = nil
        motion.stopAccelerometerUpdates(); motion.stopDeviceMotionUpdates()
        if mode == .recording { saveRecording(reason: reason) }
        if send && isRunning { link.send(.pause) }
        mode = .paused; pendingMoves = []; latest = nil
        message = profile == nil ? "Teach it your tap first" : "Ready when you are"
        updateRuntime()
    }

    func activate() {
        link.recordLifecycle("scene.active"); dimmed = false; inBackground = false; readWrist(); link.activate()
        // Sensors need a moment to speed up again after a dimmed display. Don't judge the old rate.
        startedAt = now; sampleTimes = []; awake.progress(at: startedAt)
        if resumeWhenActive {
            resumeWhenActive = false
            // Continue what the Mac is still waiting for. Mouse input itself stays off.
            if link.axisRequest != 0 { link.onAxisCalibrationRequest?(link.axisRequest) }
            else if link.gesturesArmed { standBySoon() }
        }
        updateRuntime(); sendReport()
    }
    func inactive() {
        link.recordLifecycle("scene.inactive")
        // Dimmed is not a disconnect. Setup keeps its progress and tolerates a gap.
        dimmed = true; sendReport()
    }
    func suspend() {
        inBackground = true
        guard !runtime.isRunning else { link.recordLifecycle("background.sensing"); return }
        resumeWhenActive = mode == .axes || mode == .pointing || mode == .recentering
        if isRecording { sendTaps(.init(outcome: .stopped,count: tapSession.progress.count)) }
        // A setup pause is not a cancel: the Mac keeps finished swings and waits.
        pause(send: mode != .axes,reason: "background"); link.suspend()
    }

    private func saveRecording(reason: String) {
        // Kept on this Watch only, for tuning. Self-paced recordings have no cue times.
        struct Recording: Encodable {
            let version: Int
            let device: String
            let wrist: String
            let reason: String
            let measuredHz: Int
            let cueTimes: [Double]
            let samples: [MotionSample]
        }
        guard !recordingSamples.isEmpty else { return }
        let data = Recording(version: 2,device: device,wrist: wrist.name,reason: "selfPaced."+reason,
                             measuredHz: sensorRate,cueTimes: [],samples: recordingSamples)
        recordingSamples = []
        let url = FileManager.default.urls(for: .documentDirectory,in: .userDomainMask)[0].appendingPathComponent("tap-guided-recording.json")
        if let encoded = try? JSONEncoder().encode(data) { try? encoded.write(to: url,options: .atomic) }
    }

    private func applyCalibration(_ calibration: TapCalibration) {
        guard calibration.isValid else { return }
        profile = calibration.profile; self.calibration = calibration; calibrationCount = GuidedTapSession.needed
        if let data = try? JSONEncoder().encode(calibration) { UserDefaults.standard.set(data, forKey: calibrationKey) }
    }

    private func startSensors() {
        guard motion.isAccelerometerAvailable && motion.isDeviceMotionAvailable else {
            mode = .paused; message = "Motion sensors unavailable. Use a physical Apple Watch."; return
        }
        interpreter = TapInterpreter(calibration: calibration,tuning: effectiveTuning); pendingClickTarget = nil; lastGestureSample = nil
        mapper.reset(); mapper.horizontalRange = .pi; mapper.verticalRange = .pi
        latest = nil; sampleTimes = []; pendingMoves = []; lastStableOffset = .zero; lastStableOrientation = nil
        freezeUntil = 0; lastSend = 0; sensorRate = 0
        startedAt = ProcessInfo.processInfo.systemUptime; lastTelemetry = 0
        interpreter.suppress(until: startedAt + 0.8)
        if mode == .axes {
            // Pose calibration needs orientation, not the high-rate raw stream
            // used to recognize finger vibrations. Avoid cross-stream joins.
            motion.deviceMotionUpdateInterval = 1.0/60
            motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] attitude, error in
                guard let self else { return }
                if let error { self.pause(reason: "axisSensorError"); self.message = error.localizedDescription; return }
                guard let attitude else { return }
                let r = attitude.rotationRate, q = attitude.attitude.quaternion
                self.process(.init(time: attitude.timestamp, acceleration: .init(0,0,0),
                    rotation: .init(r.x,r.y,r.z), yaw: attitude.attitude.yaw, pitch: attitude.attitude.pitch, orientation: .init(q.x,q.y,q.z,q.w)))
            }
            link.recordLifecycle("axes.sensorStarted")
            return
        }
        motion.deviceMotionUpdateInterval = 1.0/100
        motion.accelerometerUpdateInterval = 1.0/100
        // Both streams share sensor-boot timestamps. The raw accelerometer drives pulse detection.
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, error in
            guard let self else { return }
            if let error { self.pause(); self.message = error.localizedDescription; return }
            guard let data, let attitude = self.motion.deviceMotion,
                  abs(attitude.timestamp-data.timestamp) < 0.06 else { return }
            let a = data.acceleration, r = attitude.rotationRate, q = attitude.attitude.quaternion
            self.process(.init(time: data.timestamp, acceleration: .init(a.x, a.y, a.z),
                rotation: .init(r.x, r.y, r.z), yaw: attitude.attitude.yaw, pitch: attitude.attitude.pitch, orientation: .init(q.x,q.y,q.z,q.w)))
        }
    }

    private func process(_ sample: MotionSample) {
        guard sample.isFinite, mode != .paused else { return }
        if let lastGestureSample, sample.time-lastGestureSample > 0.1 {
            interpreter.resetGestures(); pendingClickTarget = nil
        }
        lastGestureSample = sample.time
        latest = sample
        sampleTimes.append(sample.time); sampleTimes.removeAll { sample.time-$0 > 1 }
        let elapsed = sampleTimes.count > 1 ? sample.time-sampleTimes[0] : 0
        // Sample at 100 Hz without invalidating the SwiftUI hierarchy on every sensor callback.
        if elapsed > 0.6, sample.time-lastTelemetry > 0.5 {
            let rate = Int((Double(sampleTimes.count-1)/elapsed).rounded())
            if sensorRate != rate { sensorRate = rate }
            lastTelemetry = sample.time
        }
        if mode != .axes && sample.time-startedAt > 3 && sensorRate < 65 {
            let wasRecording = isRecording
            pause(reason: "lowSampleRate"); calibrationIssue = true
            if dimmed { resumeWhenActive = !wasRecording }
            message = "Not enough motion data (\(sensorRate) per second). Raise your wrist and try again."
            if wasRecording { sendTaps(.init(outcome: .stopped)) }
            return
        }
        if mode == .axes {
            if sample.time-lastSend >= 1.0/40 {
                link.send(.axisPose, x: sample.yaw / .pi, y: -sample.pitch / .pi, orientation: sample.orientation)
                lastSend = sample.time
            }
            if swingDetector.stage == .complete, lastGuide.phase == .go || lastGuide.phase == .rest { restartSwing(lastGuide) }
            if let q = sample.orientation { _ = swingDetector.process(time: sample.time,pose: q) }
            if sample.time-lastGaugeUpdate >= 1.0/20 {
                lastGaugeUpdate = sample.time; gauge.swing.update(from: swingDetector)
            }
            return
        }
        if mode == .recording {
            recordingSamples.append(sample); if recordingSamples.count > 9000 { recordingSamples.removeFirst(1000) }
            let news = tapSession.process(sample)
            if sample.time-lastGaugeUpdate >= 1.0/20 { lastGaugeUpdate = sample.time; gauge.tapLevel = tapSession.level }
            if let news {
                if news.isGood || news.outcome == .doubleReady { awake.progress(at: now) }
                gauge.taps = news; calibrationCount = news.count; sendTaps(news)
                if let learned = tapSession.calibration {
                    clearTuning(); applyCalibration(learned); pause(reason: "complete"); sendReport()
                    message = "Your taps are learned"; haptic(.success); standBySoon()
                }
            }
            return
        }
        if mode == .recentering {
            switch centering.process(time: sample.time,rotation: sample.rotation.magnitude) {
            case .centered:
                mapper.recenter(yaw: sample.yaw, pitch: sample.pitch, time: sample.time)
                lastStableOffset = .zero; lastStableOrientation = sample.orientation
                interpreter.suppress(until: sample.time+0.6)
                link.send(.recenter, orientation: sample.orientation); mode = .pointing; link.recordLifecycle("pointing.centered")
                // Keep the reason on screen when the mouse was just refused.
                if !stayedOff { message = "Tap twice to turn the mouse on or off" }
                // No haptic here: its motor vibration could contaminate the tap detector.
            case .gaveUp:
                // Never go live around a moving arm. Stay in standby and wait for stillness.
                link.recordLifecycle("pointing.notStill"); stayedOff = true
                if link.hostEnabled { link.send(.pause) }
                centering = CenteringGate(start: sample.time,hasDeadline: false)
                message = "Your arm was moving, so the mouse stayed off. Hold still, then tap twice."
            case nil: break
            }
            return
        }

        let waiting = interpreter.pendingSince
        for event in interpreter.process(sample) {
            switch event {
            case .began:
                freezeUntil = sample.time + 0.12
                pendingMoves = [] // Discard the buffered lead-in to a finger pulse.
            case .detected:
                link.send(.click); tapCount += 1; awake.progress(at: now)
                message = "Finger tap detected · \(tapCount)"
            case .action(let action):
                sendGesture(action,target: pendingClickTarget)
                if action == .toggleControl { message = "Switching mouse mode…"; awake.progress(at: now) }
            case .note(let name,let detail): link.recordTap(name,detail)
            }
        }
        // A click belongs where the cursor was when its tap was felt.
        if interpreter.pendingSince != waiting {
            pendingClickTarget = interpreter.pendingSince == nil ? nil : .init(offset: lastStableOffset,orientation: lastStableOrientation)
        }

        guard mode == .pointing else { return } // Sending can end in a pause.
        if interpreter.isCandidateActive { freezeUntil = sample.time+0.12 }
        // Keep mapper timestamps live during the click freeze without forwarding a disturbed position.
        guard let offset = mapper.update(yaw: sample.yaw, pitch: sample.pitch, time: sample.time) else { return }
        guard sample.time > freezeUntil else {
            // Hold the last stable target throughout a finger pulse, while still
            // refreshing the host's motion freshness gate for longer real taps.
            if sample.time-lastSend >= 1.0/40 {
                link.send(.pose, x: lastStableOffset.x, y: lastStableOffset.y, orientation: lastStableOrientation); lastSend = sample.time
            }
            return
        }
        pendingMoves.append((sample.time, offset, sample.orientation))
        // 50 ms look-behind prevents the first acceleration spike from jerking the cursor before detection.
        if let next = pendingMoves.last(where: { sample.time-$0.time >= 0.05 }), sample.time-lastSend >= 1.0/40 {
            link.send(.pose, x: next.offset.x, y: next.offset.y, orientation: next.orientation); lastSend = sample.time
            lastStableOffset = next.offset; lastStableOrientation = next.orientation
            pendingMoves.removeAll { $0.time <= next.time }
        }
    }
    private func sendGesture(_ action: TapGestureRecognizer.Action, target: PointerPose?) {
        switch action {
        case .toggleControl: link.send(.toggleControl)
        case .singleClick:
            guard let target else { return }
            link.send(.singleClick,x: target.offset.x,y: target.offset.y,orientation: target.orientation)
        }
    }

}
