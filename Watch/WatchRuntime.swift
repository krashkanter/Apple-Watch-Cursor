import WatchKit

/// Keeps sensors and Bluetooth running when the display dims. Used only during setup and
/// while the mouse is on. watchOS limits this session type to one hour.
@MainActor
final class WatchRuntime: NSObject, @preconcurrency WKExtendedRuntimeSessionDelegate {
    private var session: WKExtendedRuntimeSession?
    private var wanted = false
    private var ending: Task<Void, Never>?
    private(set) var isRunning = false
    var onChange: ((String) -> Void)?

    /// Safe to call often. watchOS only allows a start while the app is active.
    func update(wanted: Bool) {
        self.wanted = wanted
        if !wanted {
            guard session != nil, ending == nil else { return }
            // Ending is asynchronous and only one session may exist, so moving straight
            // from one setup step to the next must reuse it.
            ending = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, let self else { return }
                self.ending = nil
                guard !self.wanted, let old = self.session else { return }
                self.session = nil; self.isRunning = false
                old.invalidate(); self.onChange?("runtime.ended")
            }
            return
        }
        ending?.cancel(); ending = nil
        if session == nil, WKApplication.shared().applicationState == .active {
            let next = WKExtendedRuntimeSession(); next.delegate = self
            session = next; next.start()
        }
    }
    func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        guard extendedRuntimeSession === session else { extendedRuntimeSession.invalidate(); return }
        isRunning = true; onChange?("runtime.started")
    }
    func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        guard extendedRuntimeSession === session else { return }
        onChange?("runtime.willExpire")
    }
    func extendedRuntimeSession(_ extendedRuntimeSession: WKExtendedRuntimeSession,
                                didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,error: Error?) {
        guard extendedRuntimeSession === session else { return }
        session = nil; isRunning = false
        onChange?("runtime.stopped reason=\(reason.rawValue) \(error?.localizedDescription ?? "")")
        // An hour is up but someone is still using it with the app in front: carry on.
        if wanted, reason == .expired { update(wanted: true) }
    }
}
