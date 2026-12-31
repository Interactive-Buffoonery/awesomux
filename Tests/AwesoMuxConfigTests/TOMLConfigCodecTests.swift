import Foundation
import Testing
import TOML
@testable import AwesoMuxConfig

@Suite("TOMLConfigCodec")
struct TOMLConfigCodecTests {
    let codec = TOMLConfigCodec()

    @Test("129 always-managed destinations are rejected before writing", arguments: [false, true])
    func alwaysManagedDestinationsOverTableLimitRejected(remote: Bool) throws {
        let entries = Dictionary(
            uniqueKeysWithValues: (0..<129).map {
                ("user@host\($0).example.com", ManagedSSHAlwaysManagedEntry(sessionName: remote ? "work" : nil))
            })
        let config = AwesoMuxConfig(workspaces: WorkspaceConfig(managedSSHAlwaysManaged: entries))
        let expectedError = ConfigLoadError.invalidValue(
            path: "workspaces.managed_ssh_always_managed",
            message: "Always-managed SSH destinations must contain at most 128 entries"
        )

        #expect(throws: expectedError) { try codec.encode(config) }
        #expect(throws: expectedError) { try codec.encodeString(config) }
    }

    private struct InvalidValueCase: Sendable {
        let source: String
        let verify: @Sendable (String, String) -> Void
    }

    private static var invalidValues: [InvalidValueCase] {
        var cases: [InvalidValueCase] = []
        for value in ["\"other\"", "42"] {
            cases.append(
                InvalidValueCase(source: defaultTOML.replacing("[appearance]", with: "[appearance]\ndefault_sidebar = \(value)")) {
                    path, _ in
                    #expect(path.contains("default_sidebar"))
                })
        }

        cases.append(
            InvalidValueCase(
                source: defaultTOML.replacing(
                    "restore_workspaces = true", with: "restore_workspaces = true\nrefresh_remote_markdown_on_launch = 1")
            ) { path, message in
                #expect(path.contains("general"))
                #expect(path.contains("refresh_remote_markdown_on_launch"))
                #expect(message.contains("Bool") || message.contains("boolean"))
            })
        do {
            let toml = defaultTOML.replacing(
                "confirm_clipboard_read = true",
                with: """
                    confirm_clipboard_read = true
                    copy_on_select = "sometimes"
                    """
            )
            cases.append(
                InvalidValueCase(source: toml) { path, _ in
                    #expect(path.contains("copy_on_select"))
                })
        }
        do {
            let toml = defaultTOML.replacing(
                #"clipboard_write_policy = "ask""#,
                with: #"clipboard_write_policy = "sometimes""#
            )
            cases.append(
                InvalidValueCase(source: toml) { path, _ in
                    #expect(path.contains("terminal"))
                    #expect(path.contains("clipboard_write_policy"))

                })
        }
        do {
            let toml = defaultTOML.replacing(
                "confirm_close_with_running_agent = false",
                with: #"confirm_close_with_running_agent = "not a bool""#
            )
            cases.append(
                InvalidValueCase(source: toml) { path, _ in
                    #expect(path.contains("confirm_close_with_running_agent"))

                })
        }
        do {
            let toml = defaultTOML.replacing(
                "terminal_background_color = \"#1e1e2e\"",
                with: "terminal_background_color = \"blue\""
            )
            cases.append(
                InvalidValueCase(source: toml) { path, message in
                    #expect(path == "appearance.terminal_background_color")
                    #expect(message.contains("#RRGGBB"))

                })
        }
        do {
            let toml = defaultTOML.replacing("font_size = 13.0", with: #"font_size = "large""#)
            cases.append(
                InvalidValueCase(source: toml) { path, message in
                    #expect(path.contains("appearance"))
                    #expect(path.contains("font_size"))
                    #expect(message.contains("Double") || message.contains("float"))

                })
        }
        do {
            let toml = defaultTOML.replacing("restore_workspaces = true", with: #"restore_workspaces = "yes""#)
            cases.append(
                InvalidValueCase(source: toml) { path, message in
                    #expect(path.contains("general"))
                    #expect(path.contains("restore_workspaces"))
                    #expect(message.contains("Bool") || message.contains("boolean"))

                })
        }
        do {
            let toml = defaultTOML.replacing("sound = true", with: #"sound = "loud""#)
            cases.append(
                InvalidValueCase(source: toml) { path, message in
                    #expect(path.contains("notifications"))
                    #expect(path.contains("sound"))
                    #expect(message.contains("Bool") || message.contains("boolean"))

                })
        }
        do {
            let toml = defaultTOML.replacing("remember_tool_trust = true", with: #"remember_tool_trust = "yes""#)
            cases.append(
                InvalidValueCase(source: toml) { path, message in
                    #expect(path.contains("agents"))
                    #expect(path.contains("remember_tool_trust"))
                    #expect(message.contains("Bool") || message.contains("boolean"))

                })
        }
        do {
            let toml = defaultTOML.replacing(#"theme = "system""#, with: #"theme = "sepia""#)
            cases.append(
                InvalidValueCase(source: toml) { path, message in
                    #expect(path.contains("appearance"))
                    #expect(path.contains("theme"))
                    #expect(message.contains("sepia") || message.contains("Theme"))

                })
        }
        do {
            let toml = defaultTOML.replacing(
                #"terminal_background_mode = "ghostty""#,
                with: #"terminal_background_mode = "catppuccin""#
            )
            cases.append(
                InvalidValueCase(source: toml) { path, _ in
                    #expect(path.contains("appearance"))
                    #expect(path.contains("terminal_background_mode"))

                })
        }
        cases.append(
            InvalidValueCase(source: "[workspaces]\ndefault_group = 123") { path, _ in
                #expect(path.contains("default_group"))
            })
        cases.append(
            InvalidValueCase(source: "[workspaces]\nconfirm_destructive_pane_action_with_running_agent = \"yes\"") { path, _ in
                #expect(path.contains("confirm_destructive_pane_action_with_running_agent"))
            })
        return cases
    }

    @Test(arguments: invalidValues)
    private func invalidValueReportsUsefulPath(entry: InvalidValueCase) throws {
        do {
            _ = try codec.decode(entry.source)
            Issue.record("expected invalid value, but decode succeeded")
        } catch ConfigLoadError.invalidValue(let path, let message) {
            entry.verify(path, message)
        } catch {
            Issue.record("expected invalid value, got \(error)")
        }
    }

}

extension TOMLConfigCodecTests {
    @Test("invalid TOML syntax reports line and column")
    func invalidSyntaxReportsLineAndColumn() throws {
        do {
            _ = try codec.decode(
                """
                [appearance]
                theme =
                """)
            Issue.record("Expected invalid syntax, but decode succeeded")
        } catch ConfigLoadError.invalidSyntax(let line, let column, let message) {
            #expect(line > 0)
            #expect(column > 0)
            #expect(!message.isEmpty)
        } catch {
            Issue.record("Expected invalid syntax, got \(error)")
        }
    }

    @Test("workspace default group is normalized when decoding TOML")
    func workspaceDefaultGroupIsNormalizedWhenDecodingTOML() throws {
        let toml = Self.defaultTOML.replacing(
            #"default_group = "awesoMux""#,
            with: #"default_group = "  Field\u0007 Ops\u202E  ""#
        )

        let decoded = try codec.decode(toml)

        #expect(decoded.workspaces.defaultGroup == "Field Ops")
    }

    @Test("oversized input is rejected by decode limits")
    func oversizedInputIsRejectedByDecodeLimits() throws {
        let oversizedData = Data(repeating: UInt8(ascii: "a"), count: 256 * 1024 + 1)

        do {
            _ = try codec.decode(oversizedData)
            Issue.record("Expected invalid value, but decode succeeded")
        } catch ConfigLoadError.invalidValue(let path, let message) {
            #expect(path == "$")
            #expect(message.contains("maximum size"))
        } catch {
            Issue.record("Expected invalid value, got \(error)")
        }
        let oversized = AwesoMuxConfig(unknownTopLevelTables: ["huge": "data = \"" + String(repeating: "x", count: 270_000) + "\""])
        do {
            _ = try codec.encode(oversized)
            Issue.record("expected encoding to reject oversized config")
        } catch ConfigLoadError.invalidValue(_, let message) {
            #expect(message.contains("maximum size"))
        } catch {
            Issue.record("expected invalidValue, got \(error)")
        }
    }

    /// Exercises every raw-line scan in one load — unknown top-level table,
    /// preserved terminal + appearance lines, a multiline value containing a
    /// header-shaped line and an escaped-quote line, all under CRLF endings.
    /// The decode path now splits the source into lines exactly once and
    /// shares that array; feeding any scan un-normalized (CRLF-carrying) or
    /// mis-scanning the multiline delimiters shows up as `\r` leakage, a
    /// spurious `[not_a_table]` capture, or an unstable re-encode here.
    @Test("combined unknown content round-trips identically through the single-split decode")
    func combinedUnknownContentRoundTripsThroughSingleSplitDecode() throws {
        let appearanceExtras = [
            "glow_strength = 0.65",
            "font_ligatures = true",
            "custom_ml = \"\"\"",
            #"\""""#,
            "[not_a_table]",
            "still content",
            "\"\"\"",
        ].joined(separator: "\n")
        let base = Self.defaultTOML
            .replacing("glow_strength = 0.65", with: appearanceExtras)
            .replacing(
                #"clipboard_write_policy = "ask""#,
                with: """
                    clipboard_write_policy = "ask"
                    custom_shell_integration = true
                    """
            )
        let toml = (base + "\n[external_tool]\nenabled = true\nnote = \"kept\"\n")
            .replacing("\n", with: "\r\n")

        let decoded = try codec.decode(toml)
        let reEncoded = try codec.encodeString(decoded)
        let reDecoded = try codec.decode(reEncoded)

        #expect(decoded.appearance.glowStrength == 0.65)
        #expect(decoded.unknownAppearanceTableLines.contains("font_ligatures = true"))
        #expect(decoded.terminal.clipboardWritePolicy == .ask)
        #expect(decoded.unknownTerminalTableLines.contains("custom_shell_integration = true"))

        // CRLF was normalized exactly once for every scan — no scan saw the
        // raw \r\n bytes.
        #expect(!decoded.unknownTerminalTableLines.contains("\r"))
        #expect(!decoded.unknownAppearanceTableLines.contains("\r"))
        #expect(decoded.unknownTopLevelTables["external_tool"]?.contains("\r") != true)
        #expect(decoded.unknownTopLevelTables["external_tool"]?.contains("enabled = true") == true)

        // The escaped-quote line did not terminate the multiline string, so
        // `[not_a_table]` stayed value content instead of becoming a table.
        #expect(decoded.unknownTopLevelTables["not_a_table"] == nil)

        #expect(reEncoded.contains("[external_tool]"))
        #expect(reEncoded.contains("enabled = true"))
        #expect(reEncoded.contains("custom_shell_integration = true"))
        #expect(reEncoded.contains("still content"))
        #expect(reEncoded.components(separatedBy: "[not_a_table]").count - 1 == 1)

        #expect(reDecoded.unknownTerminalTableLines.contains("custom_shell_integration = true"))
        #expect(reDecoded.unknownTopLevelTables["external_tool"]?.contains("enabled = true") == true)
        #expect(reDecoded.unknownTopLevelTables["not_a_table"] == nil)
        #expect(try codec.encodeString(reDecoded) == reEncoded)
    }
}

extension TOMLConfigCodecTests {
    static let defaultTOML = """
        [general]
        restore_workspaces = true
        sidebar_compact_mode = false
        menu_bar_visibility = "never"

        [appearance]
        theme = "system"
        accent = "peach"
        ui_font = "system"
        mono_font = "system-monospace"
        font_size = 13.0
        glow_strength = 0.65
        crt_scanlines = false
        cursor_glow = false
        always_show_jump_numbers = true
        terminal_theme_id = "catppuccin-latte"
        terminal_background_mode = "ghostty"
        terminal_background_color = "#1e1e2e"

        [notifications]
        muted = false
        sound = true
        respect_do_not_disturb = true
        notify_on_needs_attention = true
        dock_bounce_on_needs_attention = false
        show_workspace_details = false

        [agents]
        permission_posture = "ask_every_time"
        remember_tool_trust = true

        [terminal]
        clipboard_write_policy = "ask"
        confirm_clipboard_read = true

        [workspaces]
        default_group = "awesoMux"
        output_marks_needs_attention = true
        confirm_close_with_running_agent = false
        confirm_destructive_pane_action_with_running_agent = false

        [advanced]
        config_schema_version = 2
        """
}

struct ParsedUnknownHeaders: Decodable {
    let external: [String: [String: Bool]]
    let literalExternalTool: [String: Bool]

    enum CodingKeys: String, CodingKey {
        case external
        case literalExternalTool = "external.tool"
    }
}
