import UIKit

@MainActor final class PlaybackPreparationLease {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private(set) var expired = false
    func start(cancel: @escaping () -> Void) {
        identifier = UIApplication.shared.beginBackgroundTask(withName:"Prepare next song") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.expired = true
                PlaybackDiagnostics.shared.record("preparation_background_expired",[:])
                cancel(); self.end()
            }
        }
    }
    func end() {
        if identifier != .invalid { UIApplication.shared.endBackgroundTask(identifier); identifier = .invalid }
    }
}
