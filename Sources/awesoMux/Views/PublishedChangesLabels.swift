import Foundation

extension PublishedChangesView {
    func title(for comparison: PublishedChangesComparison) -> String {
        switch comparison {
        case .entire: String(localized: "Entire PR")
        case .firstSeen: String(localized: "First seen")
        case .comparePushes: String(localized: "Compare pushes")
        case .sinceReview: String(localized: "Since review")
        }
    }

    func fallbackExplanation(_ fallback: PublishedChangesFallback) -> String {
        switch fallback {
        case .missingCheckpoint:
            String(localized: "No review checkpoint yet. Showing the entire PR.")
        case .changedBase:
            String(localized: "The base commit changed. Showing the entire PR.")
        case .rewrittenHistory:
            String(localized: "The branch history changed. Showing the entire PR.")
        case .unavailableCheckpoint:
            String(localized: "The checkpoint commit is unavailable. Showing the entire PR.")
        }
    }

    func failureExplanation(_ error: Error) -> String {
        switch error {
        case PublishedChangesFailure.identityChanged, ForgeError.accountMismatch, ForgeError.profileChanged:
            String(localized: "Verify the connection in Source Control Settings to see this comparison.")
        case ForgeError.authenticationRequired:
            String(localized: "Sign in through Source Control Settings to see this comparison.")
        case ForgeError.forbidden, ForgeError.notFound:
            String(localized: "This connection cannot access the selected commits.")
        case ForgeError.unsupported, PublishedChangesFailure.unsupportedComparison:
            String(localized: "The provider does not have a supported comparison for these commits.")
        case ForgeError.responseTooLarge, PublishedChangesFailure.tooLarge:
            String(localized: "This comparison is too large to load here.")
        case ForgeError.offline:
            String(localized: "The commits are unavailable locally and the provider is offline.")
        case ForgeError.paused:
            String(localized: "Provider requests are paused. Try again when the connection is available.")
        default:
            String(localized: "Could not load the selected comparison.")
        }
    }
}
