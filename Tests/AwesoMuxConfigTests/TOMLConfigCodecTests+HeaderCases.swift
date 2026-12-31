import Foundation
import Testing
import TOML
@testable import AwesoMuxConfig

extension TOMLConfigCodecTests {
    static var headerCases: [RoundTripCase] {
        let codec = TOMLConfigCodec()
        var cases: [RoundTripCase] = []
        do {
            let toml =
                defaultTOML
                .replacing(
                    "glow_strength = 0.65",
                    with: "glow_strength = 0.65\nfont_ligatures = true"
                )
                .replacing("\n", with: "\r\n")
            cases.append(
                RoundTripCase(name: "crlfInputPreservesUnknownSectionKeys", source: toml) { decoded, reEncoded, _ in
                    #expect(decoded.unknownAppearanceTableLines.contains("font_ligatures = true"))
                    #expect(!decoded.unknownAppearanceTableLines.contains("\r"))
                    #expect(reEncoded.contains("font_ligatures = true"))
                })
        }
        do {
            let toml = defaultTOML.replacing(
                #"clipboard_write_policy = "ask""#,
                with: """
                    "clipboard_write_policy" = "allow"
                    "copy_on_select" = "on"
                    """
            )
            cases.append(
                RoundTripCase(name: "quotedOwnedTerminalKeysDoNotReEncodeAsUnknownLines", source: toml) { decoded, reEncoded, _ in
                    #expect(decoded.terminal.clipboardWritePolicy == .allow)
                    #expect(decoded.terminal.copyOnSelect == .enabled)
                    #expect(reEncoded.contains(#"clipboard_write_policy = "allow""#))
                    #expect(reEncoded.contains(#"copy_on_select = "on""#))
                    #expect(reEncoded.components(separatedBy: "clipboard_write_policy").count - 1 == 1)
                    #expect(reEncoded.components(separatedBy: "copy_on_select").count - 1 == 1)
                    #expect(!reEncoded.contains(#""clipboard_write_policy" = "allow""#))
                    #expect(!reEncoded.contains(#""copy_on_select" = "on""#))
                    #expect(throws: Never.self) { try codec.decode(reEncoded) }
                })
        }
        do {
            let toml = defaultTOML.replacing(
                #"clipboard_write_policy = "ask""#,
                with: """
                    'clipboard_write_policy' = "allow"
                    'copy_on_select' = "on"
                    """
            )
            cases.append(
                RoundTripCase(name: "singleQuotedOwnedTerminalKeysReload", source: toml) { decoded, reEncoded, reDecoded in
                    #expect(decoded.terminal.clipboardWritePolicy == .allow)
                    #expect(decoded.terminal.copyOnSelect == .enabled)
                    #expect(reEncoded.components(separatedBy: "copy_on_select").count - 1 == 1)
                    #expect(reEncoded.components(separatedBy: "clipboard_write_policy").count - 1 == 1)
                    #expect(!reEncoded.contains("'copy_on_select'"))
                    #expect(reDecoded.terminal.copyOnSelect == .enabled)
                    #expect(reDecoded.terminal.clipboardWritePolicy == .allow)
                })
        }
        do {
            let toml = defaultTOML.replacing(
                #"clipboard_write_policy = "ask""#,
                with: """
                    "copy\\u005Fon_select" = "on"
                    clipboard_write_policy = "ask"
                    """
            )
            cases.append(
                RoundTripCase(name: "escapedBasicStringOwnedTerminalKeysReload", source: toml) { decoded, reEncoded, _ in
                    #expect(decoded.terminal.copyOnSelect == .enabled)
                    #expect(reEncoded.components(separatedBy: "copy_on_select").count - 1 == 1)
                    #expect(throws: Never.self) { try codec.decode(reEncoded) }
                })
        }
        do {
            let toml = defaultTOML.replacing(
                #"clipboard_write_policy = "ask""#,
                with: """
                    clipboard_write_policy = "ask"
                    "emoji_\\U0001F600_key" = true
                    """
            )
            cases.append(
                RoundTripCase(name: "unicodeEscapedUnknownKeysRoundTrip", source: toml) { decoded, reEncoded, _ in
                    #expect(decoded.terminal.clipboardWritePolicy == .ask)
                    #expect(throws: Never.self) { try codec.decode(reEncoded) }
                })
        }
        do {
            let toml = defaultTOML.replacing(
                "[terminal]",
                with: #"["terminal"]"#
            )
            cases.append(
                RoundTripCase(name: "quotedTerminalHeaderReload", source: toml) { decoded, reEncoded, _ in
                    #expect(decoded.terminal.clipboardWritePolicy == .ask)
                    #expect(reEncoded.components(separatedBy: "[terminal]").count - 1 == 1)
                    #expect(!reEncoded.contains(#"["terminal"]"#))
                    #expect(throws: Never.self) { try codec.decode(reEncoded) }
                })
        }
        do {
            let replacement = [
                "",
                "   ",
                "custom_note = \"\"\"",
                "first line",
                "\"\"\"",
                #"copy_on_select = "off""#,
                #"clipboard_write_policy = "ask""#,
                "confirm_clipboard_read = true",
            ].joined(separator: "\n")
            let toml = defaultTOML.replacing(
                """
                clipboard_write_policy = "ask"
                confirm_clipboard_read = true
                """,
                with: replacement
            )

            cases.append(
                RoundTripCase(name: "leading terminal lines", source: toml) { _, reEncoded, reDecoded in
                    let thirdEncoded = try codec.encodeString(reDecoded)
                    let thirdDecoded = try codec.decode(thirdEncoded)
                    let fourthEncoded = try codec.encodeString(thirdDecoded)

                    #expect(
                        reEncoded.contains(
                            """
                            custom_note = \"\"\"
                            first line
                            \"\"\"
                            copy_on_select = "off"
                            """))
                    #expect(reDecoded.terminal.copyOnSelect == .off)
                    #expect(thirdEncoded == reEncoded)
                    #expect(fourthEncoded == reEncoded)

                })
        }
        do {
            let appearanceReplacement = [
                "",
                "   ",
                "custom_note = '''",
                "first line",
                "'''",
                "glow_strength = 0.4",
            ].joined(separator: "\n")
            let appearanceTOML = defaultTOML.replacing(
                "glow_strength = 0.65",
                with: appearanceReplacement
            )
            cases.append(
                RoundTripCase(name: "leading appearance lines", source: appearanceTOML) { _, reEncoded, reDecoded in

                    #expect(
                        reEncoded.contains(
                            """
                            custom_note = '''
                            first line
                            '''
                            glow_strength = 0.4
                            """))
                    #expect(reDecoded.appearance.glowStrength == 0.4)
                })
        }
        do {
            let headers = [
                (header: #"[workspaces.managed_ssh_always_managed."foo]bar"]"#, key: "foo]bar"),
                (header: #"[workspaces.managed_ssh_always_managed.'foo]bar']"#, key: "foo]bar"),
                (header: #"[workspaces.managed_ssh_always_managed."foo\"]bar"]"#, key: #"foo"]bar"#),
            ]

            for entry in headers {
                cases.append(
                    RoundTripCase(
                        name: entry.header,
                        source: defaultTOML + "\n[external_tool]\nenabled = true\n\n" + entry.header
                            + "\nsession_name = \"remote-session\"\n"
                    ) { decoded, _, _ in
                        #expect(decoded.unknownTopLevelTables["external_tool"] == "enabled = true")
                        #expect(decoded.workspaces.managedSSHAlwaysManaged[entry.key]?.sessionName == "remote-session")
                    })
            }
        }
        return cases
    }
}
