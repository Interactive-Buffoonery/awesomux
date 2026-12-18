/// Copy and behavior options for an awesoMux modal.
public struct AwModalConfiguration: Sendable, Equatable {
    public let title: String
    public let body: String
    public let confirmTitle: String
    public let cancelTitle: String
    public let confirmAccessibilityLabel: String?
    public let cancelAccessibilityLabel: String?
    /// The optional keyboard hint shown with the modal body. Supply a
    /// verb-specific line matching the confirm action (for example
    /// "Press ⌘Return to open. Return or Esc cancels.") — the generic
    /// "to confirm" fallback is a last resort, not a convention.
    public let keyboardHint: String?
    public let isConfirmDestructive: Bool

    public init(
        title: String,
        body: String,
        confirmTitle: String,
        cancelTitle: String,
        confirmAccessibilityLabel: String? = nil,
        cancelAccessibilityLabel: String? = nil,
        keyboardHint: String? = nil,
        isConfirmDestructive: Bool = true
    ) {
        self.title = title
        self.body = body
        self.confirmTitle = confirmTitle
        self.cancelTitle = cancelTitle
        self.confirmAccessibilityLabel = confirmAccessibilityLabel
        self.cancelAccessibilityLabel = cancelAccessibilityLabel
        self.keyboardHint = keyboardHint
        self.isConfirmDestructive = isConfirmDestructive
    }
}
