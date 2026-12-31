import AwesoMuxConfig
import Foundation

struct AgentIntegrationSettingsCardState: Equatable, Sendable {
    var provider: AgentIntegrationDisplayProvider
    var title: String
    var subtitle: String
    var binaryPlaceholder: String
    var configHomePlaceholder: String
    var templatePath: String
    var renderedPath: String
    var globalInstallPath: String
    var binaryValidation: AgentIntegrationPathValidation
    var configHomeValidation: AgentIntegrationPathValidation
    var status: AgentIntegrationSettingsStatus
    /// The on-disk installed file, when one exists. Tracked separately from
    /// `status` so an "off but installed" card can still surface the path the
    /// status badge no longer names.
    var installedPath: String?
    var isInstalledGlobally: Bool
    var isProviderEnabled: Bool
    var canUninstall: Bool
    /// False only for pre-probe placeholders, where no observation backs the
    /// status yet and install actions must stay disabled.
    var isAuthoritative: Bool = true
    /// True while a scheduled draft validation has not produced a publication
    /// yet; the displayed path validations then describe the previous input.
    var isValidating: Bool = false

    var canInstall: Bool {
        isAuthoritative && isProviderEnabled && status.allowsInstall
    }

    /// "Repair" reinstalls an already-installed global file in place; otherwise
    /// the action is a first install.
    var actionTitle: String {
        if case .installStateRepairRequired = status {
            return String(localized: "Repair state & install", comment: "Agent integration recovery action")
        }
        if status == .updateAvailable { return String(localized: "Update", comment: "Update an installed status plugin") }
        return isInstalledGlobally ? "Repair globally" : "Install"
    }

    var actionSystemImage: String {
        if case .installStateRepairRequired = status {
            return "arrow.clockwise"
        }
        return isInstalledGlobally ? "arrow.clockwise" : "square.and.arrow.down"
    }
}

enum AgentIntegrationPathValidation: Equatable, Sendable {
    case unset(String)
    case valid(String)
    case invalid(String)

    var displayText: String {
        switch self {
        case .unset(let fallback):
            "Default: \(fallback)"
        case .valid(let path):
            "Valid: \(path)"
        case .invalid(let message):
            message
        }
    }

    var blockingMessage: String? {
        switch self {
        case .unset, .valid:
            nil
        case .invalid(let message):
            message
        }
    }
}

enum AgentIntegrationSettingsStatus: Equatable, Sendable {
    case disabled
    /// No observation has landed yet; nothing about install state is known.
    case checking
    case notInstalled
    case staged
    case installed
    case needsRepair
    case updateAvailable
    case installStateRepairRequired(String)
    case blocked(String)
    /// The probe itself did not finish within the watchdog bound, so install
    /// state is unknown rather than negative.
    case timedOut

    var label: String {
        switch self {
        case .disabled:
            "Off"
        case .checking:
            String(localized: "Checking…", comment: "Agent integration card status before the first check lands")
        case .notInstalled:
            "Not installed"
        case .staged:
            "Staged"
        case .installed:
            "Installed"
        case .updateAvailable:
            "Update available"
        case .needsRepair, .installStateRepairRequired, .blocked:
            "Needs attention"
        case .timedOut:
            String(localized: "Couldn't check", comment: "Agent integration card status when checking timed out")
        }
    }

    var detail: String {
        switch self {
        case .disabled:
            "Enable this provider to integrate with awesoMux"
        case .checking:
            String(
                localized: "Looking for an installed integration.",
                comment: "Agent integration card status detail while the first check is in flight")
        case .notInstalled:
            "Template has not been installed"
        case .staged:
            "Template is rendered but not installed"
        case .installed:
            "Installed. Restart already-running provider sessions once so they load this file."
        case .updateAvailable:
            String(localized: "A newer awesoMux status plugin is available. Restart open sessions after updating.")
        case .needsRepair:
            String(localized: "Check the install location and repair the plugin to use the current setup.")
        case .installStateRepairRequired(let message):
            message
        case .blocked(let message):
            message
        case .timedOut:
            String(
                localized: "Checking this integration timed out. It will retry when you reopen this pane or edit a field.",
                comment: "Agent integration card status detail after a probe timed out")
        }
    }

    var allowsInstall: Bool {
        switch self {
        case .blocked, .disabled, .checking, .timedOut:
            false
        case .notInstalled, .staged, .installed, .needsRepair, .updateAvailable, .installStateRepairRequired:
            true
        }
    }
}

struct AgentIntegrationSettingsActionResult: Equatable, Sendable {
    var provider: AgentIntegrationInstallProvider
    var renderedPath: String
    var installedPath: String
}

extension AgentIntegrationInstallProvider {
    var displayName: String {
        switch self {
        case .openCode:
            "OpenCode"
        case .piAgent:
            "Pi"
        }
    }

    var subtitle: String {
        switch self {
        case .openCode:
            "Status plugin"
        case .piAgent:
            "Status extension"
        }
    }

    var defaultBinaryPath: String {
        switch self {
        case .openCode:
            "/opt/homebrew/bin/opencode"
        case .piAgent:
            "/opt/homebrew/bin/pi"
        }
    }

    func globalInstallPathPlaceholder(homeDirectory: URL) -> String {
        globalExtensionDirectory(configHome: globalConfigHome(homeDirectory: homeDirectory))
            .appending(path: renderedFileName)
            .path
    }
}

extension Error {
    var agentIntegrationSettingsMessage: String {
        guard let error = self as? AgentIntegrationInstallerError else {
            return localizedDescription
        }

        switch error {
        case .providerDisabled:
            return "Enable this provider first"
        case .missingTemplate:
            return "Bundled template is missing"
        case .invalidPath:
            return "Use an absolute path"
        case .executableNotFound:
            return "Executable not found"
        case .executableIsDirectory:
            return "Executable path is a directory"
        case .executableNotExecutable:
            return "Executable is not runnable"
        case .configHomeIsNotDirectory:
            return "Config home is not a directory"
        case .directoryPermissionsUpdateFailed:
            return String(
                localized: "awesoMux couldn’t make its install directory private",
                comment: "Agent integration private directory permission update error"
            )
        case .installManifestUnreadable:
            return String(localized: "Install record could not be read", comment: "Unreadable agent integration install manifest error")
        case .installManifestCorrupt:
            return String(localized: "Install record is corrupt", comment: "Corrupt agent integration install manifest error")
        case .installStateUnavailable:
            return String(
                localized: "Install state is temporarily unavailable", comment: "Unavailable agent integration install state error")
        case .unsupportedManifestVersion:
            return String(
                localized: "Install record format is not supported by this version of awesoMux",
                comment: "Unsupported agent integration install manifest error"
            )
        case .installedFileModified(let url):
            return String(localized: "Can’t verify the plugin file at \(url.path). Back it up and move it aside before reinstalling.")
        case .fileRollbackFailed(let url, _, _):
            return "Install state could not be saved and file rollback failed at \(url.path). Repair the file manually before retrying."
        case .installStateBusy:
            return "Another awesoMux instance is changing agent integrations; try again"
        }
    }
}
