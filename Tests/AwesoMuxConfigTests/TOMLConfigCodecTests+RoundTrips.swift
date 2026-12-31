import Foundation
import Testing
import TOML
@testable import AwesoMuxConfig

extension TOMLConfigCodecTests {
    struct RoundTripCase: Sendable, CustomTestStringConvertible {
        let name: String
        let source: String
        let verify: @Sendable (AwesoMuxConfig, String, AwesoMuxConfig) throws -> Void
        var testDescription: String { name }
    }

    private static var roundTripCases: [RoundTripCase] {
        var cases: [RoundTripCase] = []
        cases.append(
            RoundTripCase(name: "missingSidebarDefaultUsesWorkspaces", source: defaultTOML) { _, encoded, _ in
                #expect(encoded.contains("default_sidebar = \"workspaces\""))
            })
        for mode in ["workspaces", "agents"] {
            cases.append(
                RoundTripCase(
                    name: "sidebarDefaultRoundTrips-\(mode)",
                    source: defaultTOML.replacing("[appearance]", with: "[appearance]\ndefault_sidebar = \"\(mode)\"")
                ) { decoded, encoded, _ in
                    #expect(!decoded.unknownAppearanceTableLines.contains("default_sidebar"))
                    #expect(encoded.contains("default_sidebar = \"\(mode)\""))
                })
        }
        for version in [1, 2] {
            let source = defaultTOML.replacing("config_schema_version = 2", with: "config_schema_version = \(version)")
            cases.append(
                RoundTripCase(name: "remoteMarkdownLaunchRefreshDefaultsOffV\(version)", source: source) { decoded, _, reDecoded in
                    #expect(!GeneralConfig.defaultValue.refreshRemoteMarkdownOnLaunch)
                    #expect(!decoded.general.refreshRemoteMarkdownOnLaunch)
                    #expect(!reDecoded.general.refreshRemoteMarkdownOnLaunch)
                })
        }
        cases.append(
            RoundTripCase(
                name: "remoteMarkdownLaunchRefreshOptInRoundTrips",
                source: defaultTOML.replacing(
                    "restore_workspaces = true", with: "restore_workspaces = true\nrefresh_remote_markdown_on_launch = true")
            ) { decoded, reEncoded, reDecoded in
                #expect(
                    TOMLConfigCodec().unknownOwnedSectionKeys(inLines: ["[general]", "refresh_remote_markdown_on_launch = true"]).isEmpty)
                #expect(decoded.general.refreshRemoteMarkdownOnLaunch)
                #expect(reEncoded.contains("refresh_remote_markdown_on_launch = true"))
                #expect(reDecoded.general.refreshRemoteMarkdownOnLaunch)
            })
        do {
            let toml =
                defaultTOML + """

                    [external_tool]
                    enabled = true
                    note = "kept outside awesoMux schema"
                    """
            cases.append(
                RoundTripCase(name: "unknownTopLevelTableSurvivesLoadAndSave", source: toml) { _, reEncoded, reDecoded in
                    #expect(reEncoded.contains("[external_tool]"))
                    #expect(reEncoded.contains("enabled = true"))
                    #expect(reEncoded.contains("kept outside awesoMux schema"))
                    #expect(reDecoded.unknownTopLevelTables["external_tool"]?.contains("enabled = true") == true)
                })
        }
        do {
            let toml =
                defaultTOML + """

                    [external.tool]
                    bare = true

                    ["external.tool"]
                    quoted = true

                    ["external tool"]
                    spaced = true

                    [""]
                    empty = true

                    ["éxternal"]
                    unicode = true

                    [external."tool space"]
                    partial = true

                    ["name]#"]
                    brackets = true

                    ["quote\\\"key"]
                    escaped = true
                    """
            cases.append(
                RoundTripCase(name: "quotedUnknownTableHeadersRemainValidAndDistinct", source: toml) { decoded, reEncoded, reDecoded in
                    let parsed = try TOMLDecoder().decode(ParsedUnknownHeaders.self, from: reEncoded)

                    #expect(decoded.unknownTopLevelTables["external.tool"]?.contains("bare = true") == true)
                    #expect(decoded.unknownTopLevelTables[#""external.tool""#]?.contains("quoted = true") == true)
                    #expect(decoded.unknownTopLevelTables[#""external tool""#]?.contains("spaced = true") == true)
                    #expect(decoded.unknownTopLevelTables[#""""#]?.contains("empty = true") == true)
                    #expect(decoded.unknownTopLevelTables[#""éxternal""#]?.contains("unicode = true") == true)
                    #expect(decoded.unknownTopLevelTables[#"external."tool space""#]?.contains("partial = true") == true)
                    #expect(decoded.unknownTopLevelTables[#""name]#""#]?.contains("brackets = true") == true)
                    #expect(decoded.unknownTopLevelTables[#""quote\"key""#]?.contains("escaped = true") == true)
                    #expect(decoded.unknownTopLevelTables.count == 8)
                    #expect(reEncoded.contains("[external.tool]"))
                    #expect(reEncoded.contains(#"["external.tool"]"#))
                    #expect(reEncoded.contains(#"["external tool"]"#))
                    #expect(reEncoded.contains(#"[""]"#))
                    #expect(reEncoded.contains(#"["éxternal"]"#))
                    #expect(reEncoded.contains(#"[external."tool space"]"#))
                    #expect(reEncoded.contains(#"["name]#"]"#))
                    #expect(reEncoded.contains(#"["quote\"key"]"#))
                    #expect(reDecoded.unknownTopLevelTables.count == 8)
                    #expect(parsed.external["tool"]?["bare"] == true)
                    #expect(parsed.literalExternalTool["quoted"] == true)
                })
        }
        do {
            let toml = defaultTOML.replacing(
                #"clipboard_write_policy = "ask""#,
                with: """
                    clipboard_write_policy = "ask"
                    custom_shell_integration = true
                    """
            )
            cases.append(
                RoundTripCase(name: "unknownTerminalKeySurvivesLoadAndSave", source: toml) { decoded, reEncoded, reDecoded in
                    #expect(decoded.unknownTerminalTableLines.contains("custom_shell_integration = true"))
                    #expect(reEncoded.contains("custom_shell_integration = true"))
                    #expect(reDecoded.unknownTerminalTableLines.contains("custom_shell_integration = true"))
                })
        }
        do {
            let appearanceExtras = [
                "glow_strength = 0.65",
                "custom_ml = \"\"\"",
                #"\""""#,
                "[not_a_table]",
                "still content",
                "\"\"\"",
            ].joined(separator: "\n")
            let toml = defaultTOML.replacing("glow_strength = 0.65", with: appearanceExtras)
            cases.append(
                RoundTripCase(name: "escapedQuoteInsideMultilineStringDoesNotTerminateIt", source: toml) { decoded, reEncoded, reDecoded in
                    #expect(decoded.unknownTopLevelTables["not_a_table"] == nil)
                    #expect(reEncoded.contains("still content"))
                    #expect(reEncoded.contains("[not_a_table]"))
                    #expect(reEncoded.components(separatedBy: "[not_a_table]").count - 1 == 1)
                    #expect(reDecoded.unknownAppearanceTableLines.contains("still content"))
                })
        }
        do {
            let appearanceExtras = [
                "glow_strength = 0.65",
                "custom_prompts = [",
                "\"\"\"",
                "alpha",
                "[not_a_table]",
                "\"\"\",",
                #""beta""#,
                "]",
            ].joined(separator: "\n")
            let toml = defaultTOML.replacing("glow_strength = 0.65", with: appearanceExtras)
            cases.append(
                RoundTripCase(name: "multilineStringInsideArrayDoesNotSplitSection", source: toml) { decoded, reEncoded, reDecoded in
                    #expect(decoded.unknownTopLevelTables["not_a_table"] == nil)
                    #expect(reEncoded.contains("custom_prompts = ["))
                    #expect(reEncoded.contains("alpha"))
                    #expect(reEncoded.contains(#""beta""#))
                    #expect(reEncoded.components(separatedBy: "[not_a_table]").count - 1 == 1)
                    #expect(reDecoded.unknownAppearanceTableLines.contains(#""beta""#))
                })
        }
        do {
            let toml =
                defaultTOML
                .replacing(
                    """
                    clipboard_write_policy = "ask"
                    confirm_clipboard_read = true
                    """,
                    with: """
                        clipboard_write_policy = "ask"
                        confirm_clipboard_read = true
                        custom_multiline = \"\"\"
                        first line
                        [appearance]
                        second line
                        \"\"\"
                        """
                )
                .replacing(
                    "glow_strength = 0.65",
                    with: """
                        glow_strength = 0.65
                        custom_note = "preserved appearance extra"
                        """
                )
            cases.append(
                RoundTripCase(name: "headerShapedLineInsideMultilineExtraDoesNotCorruptLaterSectionSplice", source: toml) {
                    _, reEncoded, reDecoded in
                    #expect(
                        reEncoded.contains(
                            """
                            custom_multiline = \"\"\"
                            first line
                            [appearance]
                            second line
                            \"\"\"
                            """))
                    #expect(reEncoded.contains(#"custom_note = "preserved appearance extra""#))
                    #expect(reEncoded.components(separatedBy: "[appearance]").count - 1 == 2)
                    #expect(reDecoded.unknownTerminalTableLines.contains("[appearance]"))
                    #expect(reDecoded.unknownAppearanceTableLines.contains(#"custom_note = "preserved appearance extra""#))
                })
        }
        return cases + headerCases
    }

    @Test(arguments: roundTripCases)
    private func unknownContentRoundTrips(entry: RoundTripCase) throws {
        let decoded = try codec.decode(entry.source)
        let reEncoded = try codec.encodeString(decoded)
        let reDecoded = try codec.decode(reEncoded)
        try entry.verify(decoded, reEncoded, reDecoded)
        #expect(try codec.encodeString(reDecoded) == reEncoded)
    }
}
