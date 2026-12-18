import AwesoMuxConfig
import AwesoMuxCore

enum ManagedSSHOfferEffect: Equatable {
    case doNothing
    case present
    case convert(sessionName: RemoteSessionName?)

    /// `target` is nil when there is no pending offer for this pane, which is
    /// the overwhelmingly common case — every `.task(id:)` firing that is not a
    /// fresh SSH connection lands here.
    static func resolve(target: RemoteTarget?, config: WorkspaceConfig) -> ManagedSSHOfferEffect {
        guard let target else {
            return .doNothing
        }
        switch ManagedSSHOfferPolicy.decision(target: target, config: config) {
        case .none:
            return .doNothing
        case .offer:
            return .present
        case .connectAutomatically(let sessionName):
            return .convert(sessionName: sessionName)
        }
    }
}

enum ManagedSSHOfferEnactor {
    /// `convert` reports whether the pane was actually reconnected. A failure
    /// falls back to the prompt: the offer is one-shot and already consumed by
    /// this point, so doing nothing would drop the destination rather than
    /// defer it.
    static func enact(
        _ effect: ManagedSSHOfferEffect,
        convert: (RemoteSessionName?) -> Bool,
        present: () -> Void,
        confirm: () -> Void
    ) {
        switch effect {
        case .doNothing:
            return
        case .present:
            present()
        case .convert(let sessionName):
            if convert(sessionName) {
                confirm()
            } else {
                present()
            }
        }
    }
}
