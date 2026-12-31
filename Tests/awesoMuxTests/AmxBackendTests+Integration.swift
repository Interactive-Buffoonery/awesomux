import AwesoMuxBridgeProtocol
import AwesoMuxCore
import AwesoMuxTestSupport
import Foundation
import Testing
@testable import awesoMux

extension AmxBackendAttachCommandTests {
    enum ShellIntegrationEnvironmentCase: String, CaseIterable {
        case injectsShellIntegrationZDOTDIR
        case omitsShellIntegrationWithoutResourcesDir
        case skipUnsupportedShellIntegration = "omitsShellIntegrationForUnsupportedShells"
        case injectsFishShellIntegrationXDGDataDirs
        case distinguishesAbsentFromEmptyXDGDataDirs
        case skipFishWithoutResources = "omitsFishShellIntegrationWithoutResourcesDir"
        case omitsFishShellIntegrationForRemote
        case omitsShellIntegrationForRemote
    }

    @Test(arguments: ShellIntegrationEnvironmentCase.allCases)
    func shellIntegrationEnvironment(_ scenario: ShellIntegrationEnvironmentCase) throws {
        switch scenario {
        case .injectsShellIntegrationZDOTDIR:
            try checkInjectsShellIntegrationZDOTDIR()
        case .omitsShellIntegrationWithoutResourcesDir:
            try checkOmitsShellIntegrationWithoutResourcesDir()
        case .skipUnsupportedShellIntegration:
            try checkSkipUnsupportedShellIntegration()
        case .injectsFishShellIntegrationXDGDataDirs:
            try checkInjectsFishShellIntegrationXDGDataDirs()
        case .distinguishesAbsentFromEmptyXDGDataDirs:
            try checkDistinguishesAbsentFromEmptyXDGDataDirs()
        case .skipFishWithoutResources:
            try checkSkipFishWithoutResources()
        case .omitsFishShellIntegrationForRemote:
            try checkOmitsFishShellIntegrationForRemote()
        case .omitsShellIntegrationForRemote:
            try checkOmitsShellIntegrationForRemote()
        }
    }

    func checkInjectsShellIntegrationZDOTDIR() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-zdot"))
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                ghosttyResourcesDir: "/Apps/awesoMux.app/Contents/Resources/ghostty",
                shellPath: "/bin/zsh"
            ))
        #expect(
            command.contains(
                "'ZDOTDIR=/Apps/awesoMux.app/Contents/Resources/ghostty/shell-integration/zsh'"
            ))
        // No pre-existing ZDOTDIR → the preserve token must be absent, so the
        // integration .zshenv unsets ZDOTDIR after chaining (ghostty parity).
        #expect(!command.contains("GHOSTTY_ZSH_ZDOTDIR"))
    }

    func checkOmitsShellIntegrationWithoutResourcesDir() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-nores"))
        let missing = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                shellPath: "/bin/zsh"
            ))
        #expect(!missing.contains("ZDOTDIR"))
        let empty = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                ghosttyResourcesDir: "",
                shellPath: "/bin/zsh"
            ))
        #expect(!empty.contains("ZDOTDIR"))
    }

    func checkSkipUnsupportedShellIntegration() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-bash"))
        // bash/nu: zmx's execvpe($SHELL) spawn can't do the argv rewriting
        // (--posix+ENV / --execute) their integration needs. elvish: unlike
        // fish, it does not auto-source its integration file from
        // XDG_DATA_DIRS — ghostty's own docs say the user must explicitly
        // `use ghostty-integration` themselves, so env-only injection here
        // would neither activate it nor get cleaned up.
        for shell in ["/bin/bash", "/usr/bin/elvish", "/usr/local/bin/nu", nil] as [String?] {
            let command = try #require(
                AmxBackend.attachCommand(
                    executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                    sessionID: id,
                    socketDirectory: "/tmp/amx",
                    ghosttyResourcesDir: "/res/ghostty",
                    shellPath: shell
                ))
            #expect(!command.contains("ZDOTDIR"))
            #expect(!command.contains("XDG_DATA_DIRS"))
        }
    }

    func checkInjectsFishShellIntegrationXDGDataDirs() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-fish"))
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                ghosttyResourcesDir: "/Apps/awesoMux.app/Contents/Resources/ghostty",
                shellPath: "/usr/local/bin/fish"
            ))
        #expect(
            command.contains(
                "'GHOSTTY_SHELL_INTEGRATION_XDG_DIR=/Apps/awesoMux.app/Contents/Resources/ghostty/shell-integration'"
            ))
        // No pre-existing XDG_DATA_DIRS → prepend ghostty's own freedesktop
        // fallback default, not an empty/missing value (ghostty parity).
        #expect(
            command.contains(
                "'XDG_DATA_DIRS=/Apps/awesoMux.app/Contents/Resources/ghostty/shell-integration:/usr/local/share:/usr/share'"
            ))
    }

    func checkDistinguishesAbsentFromEmptyXDGDataDirs() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-fishxdgempty"))
        // Explicitly empty (present but ""): ghostty's own internal_os.prependEnv
        // (vendor/ghostty/src/os/env.zig) special-cases a zero-length current
        // value as "nothing to prepend onto" and returns the new value alone
        // — no trailing delimiter, no default substituted. That only happens
        // for an ABSENT XDG_DATA_DIRS (where `orelse` substitutes the
        // freedesktop default before prependEnv ever sees it).
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                ghosttyResourcesDir: "/res/ghostty",
                inheritedXDGDataDirs: "",
                shellPath: "/usr/local/bin/fish"
            ))
        #expect(command.contains("'XDG_DATA_DIRS=/res/ghostty/shell-integration'"))
        #expect(!command.contains("shell-integration:"))
        #expect(!command.contains("/usr/local/share:/usr/share"))
    }

    func checkSkipFishWithoutResources() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-fishnores"))
        let missing = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                shellPath: "/usr/local/bin/fish"
            ))
        #expect(!missing.contains("XDG_DATA_DIRS"))
        let empty = try #require(
            AmxBackend.attachCommand(
                executablePath: "/Apps/awesoMux.app/Contents/MacOS/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                ghosttyResourcesDir: "",
                shellPath: "/usr/local/bin/fish"
            ))
        #expect(!empty.contains("XDG_DATA_DIRS"))
    }

    func checkOmitsFishShellIntegrationForRemote() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-fishremote"))
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/opt/awesomux/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                remote: RemoteTarget(user: "alice", host: "box")!,
                ghosttyResourcesDir: "/res/ghostty",
                shellPath: "/usr/local/bin/fish"
            ))
        #expect(!command.contains("XDG_DATA_DIRS"))
    }

    func checkOmitsShellIntegrationForRemote() throws {
        let id = try #require(TerminalSessionID(rawValue: "abc123-zdotremote"))
        let command = try #require(
            AmxBackend.attachCommand(
                executablePath: "/opt/awesomux/amx",
                sessionID: id,
                socketDirectory: "/tmp/amx",
                remote: RemoteTarget(user: "alice", host: "box")!,
                ghosttyResourcesDir: "/res/ghostty",
                shellPath: "/bin/zsh"
            ))
        #expect(!command.contains("ZDOTDIR"))
    }
}
