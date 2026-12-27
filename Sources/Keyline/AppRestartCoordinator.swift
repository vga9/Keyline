import Foundation

/// Main-run-loop confined handoff. Restart pauses resources, never edits consent.
/// Failed preparation samples demand while suspended, then removes only its own
/// suspension. Old callbacks and repeated clicks cannot terminate a later attempt.
final class AppRestartCoordinator {
    typealias Completion = (Result<Void, Error>) -> Void
    private let microphone: RemoteMicrophoneController
    private let cancelMappings: () -> Void
    private let refreshDemand: () -> Void
    private let prepare: (@escaping Completion) -> Void
    private let ready: () -> Void
    private let failed: (Error) -> Void
    private var attempt: UUID?
    private var handoffReady = false
    var isRestarting: Bool { attempt != nil }

    init(microphone: RemoteMicrophoneController, cancelMappings: @escaping () -> Void,
         refreshDemand: @escaping () -> Void, prepare: @escaping (@escaping Completion) -> Void,
         ready: @escaping () -> Void, failed: @escaping (Error) -> Void) {
        self.microphone = microphone
        self.cancelMappings = cancelMappings
        self.refreshDemand = refreshDemand
        self.prepare = prepare
        self.ready = ready
        self.failed = failed
    }

    func restart() {
        precondition(Thread.isMainThread)
        guard attempt == nil else {
            Log.detail("[RESTART] duplicate request ignored")
            return
        }
        let token = UUID()
        attempt = token
        handoffReady = false
        Log.write("[RESTART] prepare; audio-consent=\(microphone.enabled); pausing resources")
        cancelMappings()
        microphone.suspend("restart")
        microphone.setDemand(.unknown, source: nil)
        prepare { [weak self] result in self?.complete(result, token: token) }
    }

    private func complete(_ result: Result<Void, Error>, token: UUID) {
        precondition(Thread.isMainThread)
        guard attempt == token, !handoffReady else {
            Log.detail("[RESTART] stale or repeated completion ignored")
            return
        }
        switch result {
        case .success:
            handoffReady = true
            Log.write("[RESTART] helper ready; audio-consent=\(microphone.enabled); terminating old process")
            ready()
        case let .failure(error):
            // Keep the guard active while callbacks publish UI changes.
            refreshDemand()
            microphone.resume("restart")
            attempt = nil
            Log.write("[RESTART] preparation failed; app retained; audio-consent=\(microphone.enabled); demand=\(microphone.demand)")
            failed(error)
        }
    }
}
