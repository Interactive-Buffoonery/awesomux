import Foundation

enum DiagnosticsHistoryWindow: String, CaseIterable, Identifiable {
    case fiveMinutes = "5m"
    case fifteenMinutes = "15m"
    case thirtyMinutes = "30m"
    case oneHour = "1h"

    var id: Self { self }

    var compactLabel: String {
        switch self {
        case .fiveMinutes: String(localized: "5m", comment: "Compact Diagnostics history window")
        case .fifteenMinutes: String(localized: "15m", comment: "Compact Diagnostics history window")
        case .thirtyMinutes: String(localized: "30m", comment: "Compact Diagnostics history window")
        case .oneHour: String(localized: "1h", comment: "Compact Diagnostics history window")
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .fiveMinutes: String(localized: "5 minutes", comment: "VoiceOver Diagnostics history window")
        case .fifteenMinutes: String(localized: "15 minutes", comment: "VoiceOver Diagnostics history window")
        case .thirtyMinutes: String(localized: "30 minutes", comment: "VoiceOver Diagnostics history window")
        case .oneHour: String(localized: "1 hour", comment: "VoiceOver Diagnostics history window")
        }
    }

    var duration: TimeInterval {
        switch self {
        case .fiveMinutes: 5 * 60
        case .fifteenMinutes: 15 * 60
        case .thirtyMinutes: 30 * 60
        case .oneHour: 60 * 60
        }
    }
}
