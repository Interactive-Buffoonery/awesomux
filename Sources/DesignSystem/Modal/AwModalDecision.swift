/// The user decision returned by an awesoMux modal.
public enum AwModalDecision: Sendable, Equatable {
    case confirm
    /// The user cancelled or dismissed the modal.
    case cancel
}
