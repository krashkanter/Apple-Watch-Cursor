import AppKit
import Combine
import CoreBluetooth
import AppleWatchCursorCore

/// Live measurement shown during setup. Kept apart from the main model and refreshed at
/// about 25 Hz, so drawing never holds up sensor handling or redraws the whole window.
@MainActor
final class LiveGauge: ObservableObject {
    struct Snapshot: Equatable {
        var stage: SwingDetector.Stage = .resting
        var angles = ArmAngles.zero
        var target = PointingSession.normalTarget
        var hold = 0.0
        var wobble = 0.0
        var steady = false
        var opposite = false
        var offCourse = false
        var guidance = ""
    }
    @Published fileprivate(set) var snapshot = Snapshot()
    @Published fileprivate(set) var signal: SignalMeter.State = .asleep
    @Published fileprivate(set) var rate = 0
}

@MainActor
// Core Bluetooth is explicitly configured to deliver every callback on the main queue.
final class MacPilotModel: NSObject, ObservableObject, @preconcurrency CBPeripheralManagerDelegate {
    @Published private(set) var bluetooth = "Bluetooth is stopped"
    @Published private(set) var advertising = false
    @Published private(set) var paired = false
    @Published private(set) var enabled = false
    @Published private(set) var permission = false
    @Published private(set) var approvalPending = false
    @Published private(set) var hasTrustedWatch = false
    @Published private(set) var offset = PointerOffset.zero
    @Published private(set) var tapCount = 0
    @Published private(set) var mouseClickCount = 0
    private var lastToggle = -Double.infinity
    private var activationGraceUntil = 0.0
    @Published private(set) var event = "Waiting for your Watch"
    @Published private(set) var motionStatus = "No Watch connected"
    @Published var practiceOnly = false { didSet { if practiceOnly != oldValue { disable(); event = "Mode changed. Enable again when ready." } } }
    @Published var flipHorizontal = true { didSet { UserDefaults.standard.set(flipHorizontal, forKey: "flipHorizontal") } }
    @Published var flipVertical = false { didSet { UserDefaults.standard.set(flipVertical, forKey: "flipVertical") } }
    @Published var verticalGain = 2.0 { didSet { UserDefaults.standard.set(verticalGain, forKey: "verticalGain") } }
    enum SetupPage: Int, CaseIterable {
        case connect, taps, pointing, tryIt, live
        var title: String { ["Connect","Taps","Pointing","Try it","Go live"][rawValue] }
    }
    enum PointingState: Equatable { case idle, waiting, measuring, done, stopped }
    @Published var showSetup = false
    @Published private(set) var setupPage: SetupPage = .connect
    @Published private(set) var pointingState: PointingState = .idle
    @Published private(set) var pointingProblem = ""
    @Published private(set) var pointingStep: SwingDirection? = .down
    @Published private(set) var pointingNote: String?
    @Published private(set) var swings: [SwingDirection: Swing] = [:]
    @Published private(set) var watch: WatchReport?
    @Published private(set) var tapProgress: TapProgress?
    @Published private(set) var tapsRunning = false
    @Published private(set) var practice = TargetPractice()
    @Published private(set) var practiceTaps = 0
    @Published private(set) var practiceDoubleTap = false
    let gauge = LiveGauge()
    /// Older Watch apps cannot report this, so nil means unknown.
    var tapsReady: Bool? { watch?.tapsReady }
    /// The saved taps still work, but were learned before double taps were.
    var shouldRedoTaps: Bool { watch.map { $0.tapsReady && !$0.doubleReady } ?? false }
    var wristName: String { (watch?.wrist ?? .init()).name.lowercased() }
    private var session = PointingSession()
    private var signal = SignalMeter()
    private var tapAttempt: UInt8 = 0
    private var guideVersion: UInt8 = 0
    private var lastGaugeUpdate = 0.0
    private var lastOffsetUpdate = 0.0
    private var latestOrientation: Quaternion?
    @Published private(set) var hasAxisCalibration = false
    private var axisFrames = 0
    private var previousAxisFrames = 0
    private var axisProfile: AxisCalibrationProfile?
    private var orientationProfile: OrientationCalibrationProfile?
    private var orientationNeutral: Quaternion?
    /// The Watch owns these. Nil until it reports them.
    @Published private(set) var tapTuning: TapTuning?
    private var tuningRequest: TuningRequest?
    private var accelerator = PointerAccelerator()
    @Published var acceleration = false { didSet { UserDefaults.standard.set(acceleration,forKey: "pointerAcceleration"); accelerator.reset(to: filteredOrientationOffset) } }
    @Published var accelerationStrength = 0.5 { didSet { UserDefaults.standard.set(accelerationStrength,forKey: "pointerAccelerationStrength") } }
    private var filteredOrientationOffset = PointerOffset.zero
    private var lastOrientationPacket = 0.0
    private let orientationProfileKey = "Apple-Watch-Cursor.orientationCalibration.v1"
    private var axisTransition: Task<Void, Never>?
    private var axisRequest: UInt8 = 0
    private var nextAxisRequest: UInt8 = 0
    private var axisActive: Bool { axisRequest != 0 }
    private let axisProfileKey = "Apple-Watch-Cursor.axisCalibration.v1"
    var gestureStandby: Bool { paired && hasAxisCalibration && !axisActive }
    var modeTitle: String {
        if enabled { return practiceOnly ? "PRACTICE" : "MOUSE ON" }
        if !paired { return "CONNECT WATCH" }
        if !hasAxisCalibration { return "SET UP POINTING" }
        if !practiceOnly && !permission { return "ALLOW ACCESSIBILITY" }
        return "STANDBY · DOUBLE TAP TO START"
    }
    private let pointer = PointerController()
    private var manager: CBPeripheralManager?
    private var command: CBMutableCharacteristic?
    private var statusCharacteristic: CBMutableCharacteristic?
    private var subscribers: [UUID: CBCentral] = [:]
    private var gate = SessionGate()
    private var timer: Timer?
    private var tapFeedback = TapFeedback()
    private var lastMotion: Double = 0
    private var receivedMoves = 0
    private var lastMetricsTime = 0.0
    private var previousMoves = 0
    private var lastStatuses: [UUID: Data] = [:]
    private var pendingStatuses = Set<UUID>()
    private var trustedWatch: UUID?
    private var pendingRequest: (central: CBCentral, frame: CommandFrame)?
    private var escapeMonitor: Any?
    private var sleepObserver: NSObjectProtocol?
    private var wantAdvertising = false
    private let journal = ConnectionJournal(component: "Mac")
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    override init() {
        super.init()
        UserDefaults.standard.register(defaults: ["flipHorizontal": true, "flipVertical": false, "verticalGain": 2.0, "pointerAccelerationStrength": 0.5])
        flipHorizontal = UserDefaults.standard.bool(forKey: "flipHorizontal")
        flipVertical = UserDefaults.standard.bool(forKey: "flipVertical")
        verticalGain = min(4, max(0.5, UserDefaults.standard.double(forKey: "verticalGain")))
        acceleration = UserDefaults.standard.bool(forKey: "pointerAcceleration")
        accelerationStrength = min(1,max(0,UserDefaults.standard.double(forKey: "pointerAccelerationStrength")))
        trustedWatch = UserDefaults.standard.string(forKey: "trustedWatch").flatMap(UUID.init(uuidString:))
        hasTrustedWatch = trustedWatch != nil
        journal.record("app.started", detail: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown")
        if let data = UserDefaults.standard.data(forKey: axisProfileKey),
           let saved = try? JSONDecoder().decode(AxisCalibrationProfile.self, from: data), saved.isValid {
            axisProfile = saved; hasAxisCalibration = true
        }
        if let data = UserDefaults.standard.data(forKey: orientationProfileKey),
           let saved = try? JSONDecoder().decode(OrientationCalibrationProfile.self,from: data), saved.isValid {
            orientationProfile = saved; hasAxisCalibration = true
        }
        permission = pointer.hasPermission
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
        // Escape works while this app is focused; global emergency action is the menu-bar Pause.
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.disable() }
            return event
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.stop() } }
        if !hasAxisCalibration { showSetup = true }
        start()
    }

    func start() {
        wantAdvertising = true
        if manager == nil { manager = CBPeripheralManager(delegate: self, queue: .main) }
        else if manager?.state == .poweredOn { installService() }
    }

    func stop() {
        stopPointing("Bluetooth was stopped.")
        wantAdvertising = false; manager?.stopAdvertising(); manager?.removeAllServices()
        advertising = false; command = nil; statusCharacteristic = nil; subscribers.removeAll()
        gate.reset(); paired = false; enabled = false; lastStatuses = [:]; pendingStatuses = []
        pendingRequest = nil; approvalPending = false
        bluetooth = "Bluetooth is stopped"; event = "Session stopped"
    }

    func forgetWatch() {
        stopPointing("That Watch was forgotten.")
        gate.reset(); enabled = false; paired = false
        trustedWatch = nil; hasTrustedWatch = false; pendingRequest = nil; approvalPending = false
        UserDefaults.standard.removeObject(forKey: "trustedWatch")
        event = "Watch forgotten. Trust a Watch to reconnect."; publishStatus()
        journal.record("trust.forgotten")
    }

    func trustPendingWatch() {
        guard let request = pendingRequest else { return }
        trustedWatch = request.central.identifier; hasTrustedWatch = true
        UserDefaults.standard.set(request.central.identifier.uuidString, forKey: "trustedWatch")
        gate.reset(); guideVersion = request.frame.guideVersion; watch = nil
        paired = gate.authorize(request.frame, from: request.central.identifier,
                                trustedCentral: request.central.identifier, now: now)
        manager?.setDesiredConnectionLatency(.low, for: request.central)
        enabled = false; approvalPending = false; pendingRequest = nil
        event = "Watch trusted. Future connections are automatic."; journal.record("trust.approved")
        publishStatus()
    }

    func setEnabled(_ value: Bool) {
        guard value else { disable(); return }
        // Setup is always a rehearsal. The real cursor can only start from its last page.
        guard !showSetup || setupPage == .live else { disable(); return }
        permission = pointer.hasPermission
        let age = receivedMoves > 0 ? now-lastMotion : nil
        if let block = MouseControlPolicy.block(paired: paired,calibrated: hasAxisCalibration,calibrating: axisActive,
                                                permission: permission,practice: practiceOnly,motionAge: age) {
            disable(); event = block.rawValue
            journal.record("input.blocked",detail: block.rawValue)
            if block == .permission { requestPermission() }
            return
        }
        pointer.selectPrimaryDisplay()
        gate.setEnabled(true); enabled = gate.enabled; activationGraceUntil = now+3
        event = practiceOnly ? "Practice on · double finger tap to pause" : "Mouse on · primary display · double finger tap to pause"
        showSetup = false
        journal.record("input.enabled",detail: practiceOnly ? "Practice" : "Live primary display")
        publishStatus()
    }

    func disable() {
        if enabled { journal.record("input.paused", detail: "Mac Pause or mode change") }
        gate.setEnabled(false); enabled = false
        event = "Mouse paused · double finger tap to resume"; publishStatus()
    }
    func requestPermission() { pointer.requestPermission(); permission = pointer.hasPermission }

    private func tick() {
        refreshSignal()
        if enabled, now > activationGraceUntil, now-lastMotion > 1 {
            disable(); event = "Wrist data paused · wake Watch, then double tap to resume"
            journal.record("input.paused",detail: "No fresh wrist movement for one second")
        }
        let previousPermission = permission
        permission = pointer.hasPermission
        if previousPermission && !permission { disable(); event = "Accessibility permission was removed" }
        if gate.pauseIfStale(now: now) {
            enabled = false; event = "Watch messages delayed. Pairing kept; enable again when ready."
            journal.record("input.paused", detail: "No Watch messages for 1.5 seconds")
        }
        if gate.expire(now: now) {
            paired = false; enabled = false; event = "Pairing expired after five minutes without messages."
            journal.record("pairing.expired")
        }
        let motionStatus = !paired ? "No Watch connected" : receivedMoves == 0 ? "Start pointing on Watch" :
            now-lastMotion < 1 ? "Receiving wrist data" : "Connected · waiting for wrist data"
        if self.motionStatus != motionStatus { self.motionStatus = motionStatus }
        if paired, now-lastMetricsTime > 5 {
            // Skip idle entries so they don't push useful events out of the bounded journal.
            if enabled || receivedMoves != previousMoves { journal.record("motion.received", detail: "\(receivedMoves-previousMoves) frames; enabled=\(enabled); lastFrameAge=\(String(format: "%.1f", now-lastMotion))s") }
            if axisActive {
                journal.record("axes.stream", detail: "\(axisFrames-previousAxisFrames) frames; \(session.detector.stage); wobble=\(String(format: "%.1f",session.detector.wobble))deg")
                previousAxisFrames = axisFrames
            }
            previousMoves = receivedMoves; lastMetricsTime = now
        }
        publishStatus()
    }

    private func installService() {
        guard wantAdvertising, command == nil else { return }
        let command = CBMutableCharacteristic(type: CBUUID(string: PilotBluetooth.command),
            properties: [.write, .writeWithoutResponse], value: nil, permissions: [.writeable])
        let status = CBMutableCharacteristic(type: CBUUID(string: PilotBluetooth.status),
            properties: [.read, .notify], value: nil, permissions: [.readable])
        let service = CBMutableService(type: CBUUID(string: PilotBluetooth.service), primary: true)
        service.characteristics = [command, status]
        self.command = command; statusCharacteristic = status
        manager?.add(service)
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn: bluetooth = "Ready to connect"; installService()
        case .poweredOff: bluetooth = "Turn on Bluetooth"; disconnected()
        case .unauthorized: bluetooth = "Allow Bluetooth in System Settings"; disconnected()
        case .unsupported: bluetooth = "Bluetooth LE is unavailable"; disconnected()
        default: bluetooth = "Checking Bluetooth…"; disconnected()
        }
    }

    private func disconnected() {
        stopPointing("Bluetooth is off.")
        advertising = false; command = nil; statusCharacteristic = nil
        subscribers.removeAll(); gate.reset(); paired = false; enabled = false; lastStatuses = [:]
        pendingStatuses = []; pendingRequest = nil; approvalPending = false
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard error == nil, wantAdvertising else {
            bluetooth = error?.localizedDescription ?? "Bluetooth is stopped"; command = nil; return
        }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: PilotBluetooth.service)],
                                     CBAdvertisementDataLocalNameKey: "Apple-Watch-Cursor · \(Host.current().localizedName ?? "Mac")"])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        advertising = error == nil && wantAdvertising
        bluetooth = error?.localizedDescription ?? "Visible to your Watch"
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        subscribers[central.identifier] = central; lastStatuses[central.identifier] = nil; publishStatus()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        journal.record("bluetooth.unsubscribed")
        if gate.central == central.identifier { tapTuning = nil; tuningRequest = nil }
        subscribers.removeValue(forKey: central.identifier)
        lastStatuses[central.identifier] = nil; pendingStatuses.remove(central.identifier)
        if pendingRequest?.central.identifier == central.identifier { pendingRequest = nil; approvalPending = false }
        if gate.central == central.identifier {
            waitForWatch(); watch = nil
            gate.reset(); paired = false; enabled = false; event = "Watch disconnected. Waiting for automatic reconnect."
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == CBUUID(string: PilotBluetooth.status) else {
            peripheral.respond(to: request, withResult: .attributeNotFound); return
        }
        let data = status(for: request.central.identifier).encode()
        guard request.offset <= data.count else { peripheral.respond(to: request, withResult: .invalidOffset); return }
        request.value = data.subdata(in: request.offset..<data.count)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        // Core Bluetooth may coalesce writes. Validate the complete batch before applying input.
        var frames: [CommandFrame] = []
        for request in requests {
            guard request.offset == 0, request.central.identifier == first.central.identifier,
                  request.characteristic.uuid == CBUUID(string: PilotBluetooth.command),
                  let value = request.value, let frame = CommandFrame(data: value) else {
                peripheral.respond(to: first, withResult: .invalidAttributeValueLength); return
            }
            frames.append(frame)
        }
        guard let frame = frames.first else {
            peripheral.respond(to: first, withResult: .invalidAttributeValueLength); return
        }
        if frame.kind == .hello {
            guard frames.count == 1, subscribers[first.central.identifier] != nil else {
                peripheral.respond(to: first, withResult: .insufficientAuthorization); return
            }
            guard trustedWatch == first.central.identifier else {
                if gate.central == nil {
                    pendingRequest = (first.central, frame); approvalPending = true
                    event = "A Watch wants to connect. Click Trust this Watch."
                    journal.record("trust.requested")
                }
                peripheral.respond(to: first, withResult: .success); publishStatus(); return
            }
            if gate.session != frame.session { waitForWatch(); gate.reset() }
            let accepted = gate.authorize(frame, from: first.central.identifier,
                                          trustedCentral: first.central.identifier, now: now)
            if accepted { guideVersion = frame.guideVersion }
            if accepted { peripheral.setDesiredConnectionLatency(.low, for: first.central) }
            paired = gate.central != nil; enabled = gate.enabled
            if accepted { event = "Trusted Watch connected. Enable control when ready."; journal.record("pairing.accepted") }
            peripheral.respond(to: first, withResult: accepted ? .success : .insufficientAuthorization)
            publishStatus(); return
        }
        var draft = gate
        var acceptedFrames: [CommandFrame] = []
        for frame in frames {
            guard draft.accept(frame, from: first.central.identifier, now: now) else {
                // Delayed/duplicate frames from this authenticated session are
                // discarded, not treated as a new pairing failure.
                if draft.owns(frame, from: first.central.identifier) { continue }
                journal.record("command.rejected", detail: "Session mismatch")
                peripheral.respond(to: first, withResult: .insufficientAuthorization); return
            }
            acceptedFrames.append(frame)
        }
        gate = draft; enabled = gate.enabled
        peripheral.respond(to: first, withResult: .success)
        for frame in acceptedFrames { apply(frame) }
    }

    private func mapPointer(_ frame: CommandFrame) -> PointerOffset {
        let input: PointerOffset
        if let q = frame.orientation, let profile = orientationProfile,
           let neutral = orientationNeutral, let mapped = profile.offset(from: neutral,to: q) {
            input = mapped
        } else if frame.kind == .angularMove || frame.kind == .singleClick || frame.kind == .pose {
            let angles = PointerOffset(x: frame.x * .pi,y: frame.y * .pi)
            input = axisProfile?.map(angles) ?? .init(x: angles.x/0.40,y: angles.y/0.32)
        } else { input = .init(x: frame.x,y: frame.y) }
        return input.adjusted(verticalGain: verticalGain,flipX: flipHorizontal,flipY: flipVertical)
    }

    private func apply(_ frame: CommandFrame) {
        switch frame.kind {
        case .move, .angularMove, .pose:
            guard !axisActive else { return }
            receivedMoves += 1; signal.frame(at: now); latestOrientation = frame.orientation
            let target = mapPointer(frame)
            var next = target
            if frame.orientation != nil, orientationProfile != nil {
                let dt = now-lastOrientationPacket
                let a = dt > 0 && dt < 0.2 ? 1-exp(-dt/0.055) : 1
                filteredOrientationOffset.x += (target.x-filteredOrientationOffset.x)*a
                filteredOrientationOffset.y += (target.y-filteredOrientationOffset.y)*a
                lastOrientationPacket = now; next = filteredOrientationOffset
            }
            if acceleration { next = accelerator.move(to: next,target: target,dt: now-lastMotion,strength: accelerationStrength) }
            lastMotion = now
            if enabled && !practiceOnly { pointer.move(x: next.x, y: next.y) }
            guard now-lastOffsetUpdate >= 1.0/30 else { return }
            lastOffsetUpdate = now; offset = next
            if showSetup, setupPage == .tryIt { practice.process(time: now,offset: next) }
        case .recenter:
            guard !axisActive else { return }
            if let q = frame.orientation { orientationNeutral = q }
            filteredOrientationOffset = .zero; lastOrientationPacket = now; accelerator.reset()
            latestOrientation = frame.orientation; offset = .zero; event = "Recentered"; lastMotion = now
            if enabled && !practiceOnly { pointer.move(x: 0, y: 0) }
        case .click:
            tapCount += 1
            event = enabled ? "Finger tap detected" : "Tap detected · double tap to enter mouse mode"
            journal.record("tap.received",detail: "Detection only; awaiting single/double classification")
        case .singleClick:
            if showSetup {
                if setupPage == .tryIt { practiceTaps += 1; event = "Practice tap" }
                return
            }
            permission = pointer.hasPermission
            let outcome = tapFeedback.receive(now: now,enabled: enabled && !axisActive,practiceOnly: practiceOnly,
                                               hasPermission: permission,lastMotion: receivedMoves > 0 ? lastMotion : nil)
            journal.record("tap.single",detail: outcome.rawValue)
            switch outcome {
            case .liveClick:
                let mapped = mapPointer(frame), target = acceleration ? accelerator.place(of: mapped) : mapped
                pointer.move(x: target.x,y: target.y); pointer.click(x: target.x,y: target.y); mouseClickCount += 1
                event = "Finger tap → click"
            case .practice: event = "Single tap · practice click"
            case .paused: event = "Single tap · mouse is paused"
            case .permissionRequired: event = "Allow Accessibility for mouse control"
            case .staleMotion: event = "Click ignored · wake Watch for fresh wrist data"
            case .rateLimited: event = "Click ignored · too close to the last click"
            }
        case .toggleControl:
            guard now-lastToggle > 0.6 else { return }
            lastToggle = now
            if showSetup, setupPage != .live { practiceDoubleTap = setupPage == .tryIt; return }
            journal.record("gesture.doubleTap",detail: enabled ? "Exit mouse mode" : "Enter mouse mode")
            if enabled { disable() } else { setEnabled(true) }
        case .pause:
            if axisActive, pointingState != .done { stopPointing("Stopped on your Watch. Finished swings are kept.") }
            enabled = false; event = "Paused from Watch"
            journal.record("input.paused", detail: "Watch requested pause"); publishStatus()
        case .axisCalibrationReady:
            guard axisActive, pointingState == .waiting || pointingState == .measuring, Int((frame.x*255).rounded()) == Int(axisRequest) else { return }
            pointingState = .measuring; session.redoCurrent(); refreshPointing(force: true)
            journal.record("axes.watchReady")
        case .axisSample:
            if axisActive { stopPointing("Update Apple-Watch-Cursor on your Watch, then try again.") }
        case .axisPose:
            guard axisActive, pointingState != .waiting, let q = frame.orientation else { return }
            axisFrames += 1; signal.frame(at: now)
            guard pointingState == .measuring else { return }
            let result = session.process(time: now,pose: q)
            if let result { handle(result) }
            refreshPointing(force: result != nil)
        case .watchReport:
            guard let report = WatchReport(frame) else { return }
            if report != watch { journal.record("watch.report",detail: "\(report.wrist.name); taps=\(report.tapsReady); doubles=\(report.doubleReady); staysAwake=\(report.staysAwake); dimmed=\(report.dimmed)") }
            watch = report; session.setWrist(report.wrist)
        case .tapTuning:
            guard let value = TapTuning(frame) else { return }
            tapTuning = value; tuningRequest = nil; publishStatus()
            journal.record("tuning.reported",detail: String(format: "single=%.2f window=%.2f",value.single,value.window))
        case .tapProgress:
            guard tapsRunning, let progress = TapProgress(frame) else { return }
            tapProgress = progress
            if progress.outcome == .done || progress.outcome == .stopped {
                tapsRunning = false; journal.record("taps.\(progress.outcome)"); publishStatus()
            }
        default: break
        }
    }

    // MARK: Guided setup

    /// What the Watch should be showing right now.
    private var guide: GuideState {
        if tapsRunning { return .init(step: .taps,phase: .go,attempt: tapAttempt) }
        if axisActive {
            guard let step = session.step else { return .init(step: .right,phase: .done,attempt: session.attempt) }
            let phase: GuideState.Phase
            switch session.detector.stage {
            case .resting: phase = session.note == nil ? .rest : .retry
            case .ready, .moving: phase = .go
            case .returning, .complete: phase = .back
            }
            return .init(step: step == .down ? .down : .right,phase: phase,attempt: session.attempt,
                         target: UInt8(session.detector.target))
        }
        guard showSetup, setupPage != .connect else { return .init() }
        return .init(step: setupPage == .tryIt || setupPage == .live ? .tryIt : .between)
    }

    func openSetup(_ page: SetupPage? = nil) {
        disable(); showSetup = true
        showPage(page ?? (!paired ? .connect : tapsReady == false || shouldRedoTaps ? .taps : .pointing))
    }

    func showPage(_ page: SetupPage) {
        guard page == .connect || paired else { setupPage = .connect; return }
        endMeasuring(); disable(); setupPage = page; tapProgress = nil
        if page == .tryIt { restartPractice() }
        if page == .pointing { pointingState = .idle; session = PointingSession(wrist: watch?.wrist ?? .init()); refreshPointing(force: true) }
        event = page.title; publishStatus()
    }

    func closeSetup() {
        endMeasuring(); pointingState = .idle; tapProgress = nil; publishStatus()
    }

    func beginTaps() {
        guard paired else { return }
        disable(); tapAttempt = tapAttempt == 255 ? 1 : tapAttempt+1
        tapProgress = TapProgress(); tapsRunning = true
        journal.record("taps.requested"); publishStatus()
    }

    func setTuning(single: Double? = nil,window: Double? = nil) {
        guard paired, let old = tapTuning else { return }
        let new = TapTuning(single: single ?? old.single,window: window ?? old.window)
        guard new != old else { return }
        tapTuning = new; tuningRequest = .set(new); publishStatus()
    }
    /// The Watch answers with its learned times.
    func resetTuning() { guard paired, tapTuning != nil else { return }; tuningRequest = .useLearned; publishStatus() }

    func restartPractice() { practice = TargetPractice(); practiceTaps = 0; practiceDoubleTap = false; recenterHere() }

    func goLive() { practiceOnly = false; setEnabled(true) }

    /// Makes the current arm pose the middle of the screen.
    func recenterHere() {
        guard let latestOrientation, now-lastMotion < 1 else { return }
        orientationNeutral = latestOrientation; filteredOrientationOffset = .zero; offset = .zero; accelerator.reset()
    }

    func beginPointing() {
        guard paired else { return }
        disable(); session = PointingSession(wrist: watch?.wrist ?? .init()); requestPointing()
    }
    func startPointingOver() { session.startOver(); resumePointing() }
    func redoPointing(_ direction: SwingDirection? = nil) {
        if let direction { session.redo(direction) } else { session.redoCurrent() }
        resumePointing()
    }
    /// Continues with the swings already measured.
    func resumePointing() {
        guard paired else { pointingProblem = "Your Watch isn't connected yet."; return }
        if axisActive, pointingState == .measuring || pointingState == .waiting { refreshPointing(force: true) } else { requestPointing() }
    }
    private func requestPointing() {
        axisTransition?.cancel(); disable(); signal.reset()
        axisFrames = 0; previousAxisFrames = 0
        nextAxisRequest = nextAxisRequest == 255 ? 1 : nextAxisRequest+1
        axisRequest = nextAxisRequest; pointingState = .waiting; pointingProblem = ""
        journal.record("axes.requested"); refreshPointing(force: true)
    }

    private func handle(_ result: PointingSession.Event) {
        switch result {
        case .go, .reached: break
        case .interrupted: journal.record("axes.interrupted",detail: "Finished swings kept")
        case .retry(let reason): journal.record("axes.swingRetry",detail: reason)
        case .accepted(let swing): recordSwing(swing)
        case .finished(let profile):
            if let last = session.results[.right] { recordSwing(last) }
            guard profile.isValid, let data = try? JSONEncoder().encode(profile) else { stopPointing("Couldn't save. Please try again."); return }
            UserDefaults.standard.set(data,forKey: orientationProfileKey)
            orientationProfile = profile; hasAxisCalibration = true
            flipHorizontal = false; flipVertical = false; verticalGain = 1
            offset = .zero; lastMotion = 0; pointingState = .done
            event = "Pointing is set up"; journal.record("axes.saved")
            // Let the Watch show and tap out "done" before it starts listening for finger taps.
            let request = axisRequest
            axisTransition = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !Task.isCancelled, let self, self.axisRequest == request else { return }
                self.axisRequest = 0; self.publishStatus()
            }
        }
    }
    private func recordSwing(_ swing: Swing) {
        let v = swing.vector*(180 / .pi)
        journal.record("axes.swingAccepted",detail: String(format: "%@; %.1fdeg; twist=%.1f tilt=%.1f turn=%.1f",swing.direction.title,swing.degrees,v.x,v.y,v.z))
    }

    private func refreshPointing(force: Bool = false) {
        guard force || now-lastGaugeUpdate >= 1.0/25 else { return }
        lastGaugeUpdate = now
        let d = session.detector
        gauge.snapshot = .init(stage: d.stage,angles: d.angles,target: d.target,hold: d.holdProgress,wobble: d.wobble,
                               steady: d.isSteady,opposite: d.stage == .moving && d.isOpposite,
                               offCourse: d.stage == .moving && d.isOffCourse,guidance: session.guidance)
        if pointingStep != session.step { pointingStep = session.step }
        if pointingNote != session.note { pointingNote = session.note }
        if swings != session.results { swings = session.results }
        if force { refreshSignal() }
        publishStatus()
    }

    private func refreshSignal() {
        var state = signal.state(now: now), rate = signal.rate(now: now)
        if tapsRunning || (showSetup && setupPage == .taps) {
            // Taps are measured on the Watch; only its heartbeat reaches the Mac here.
            let age = now-gate.lastSeen
            state = !paired || age > 4 ? .asleep : age > 1.5 ? .patchy : .live; rate = 0
        }
        if gauge.signal != state { gauge.signal = state }
        if gauge.rate != rate { gauge.rate = rate }
    }

    /// The Watch went away mid-setup. Keep every finished swing and continue when it returns.
    private func waitForWatch() {
        tapsRunning = false
        guard axisActive, pointingState != .done else { return }
        pointingState = .waiting; journal.record("axes.waitingForWatch"); refreshPointing(force: true)
    }

    private func endMeasuring() {
        axisTransition?.cancel(); axisTransition = nil; axisRequest = 0; tapsRunning = false
    }

    private func stopPointing(_ reason: String) {
        tapsRunning = false
        guard axisActive else { return }
        axisTransition?.cancel(); axisRequest = 0
        if pointingState != .done { pointingState = .stopped; pointingProblem = reason }
        journal.record("axes.stopped",detail: reason); publishStatus()
    }

    private func status(for central: UUID) -> HostStatus {
        if gate.central == central {
            return .init(paired: true, enabled: enabled, accessibility: permission, session: gate.session, axisCalibrationRequest: axisRequest, gesturesArmed: gestureStandby, supportsOrientation: true,
                         guide: guideVersion > 0 ? guide : nil,tuning: guideVersion > 0 ? tuningRequest : nil)
        }
        if let pendingRequest, pendingRequest.central.identifier == central {
            return .init(session: pendingRequest.frame.session, approvalPending: true)
        }
        return .init()
    }
    private func publishStatus() {
        guard let manager, let statusCharacteristic else { return }
        for (identifier, central) in subscribers {
            let data = status(for: identifier).encode()
            guard data != lastStatuses[identifier] || pendingStatuses.contains(identifier) else { continue }
            if manager.updateValue(data, for: statusCharacteristic, onSubscribedCentrals: [central]) {
                lastStatuses[identifier] = data; pendingStatuses.remove(identifier)
            } else { pendingStatuses.insert(identifier) }
        }
    }
    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) { publishStatus() }
}
