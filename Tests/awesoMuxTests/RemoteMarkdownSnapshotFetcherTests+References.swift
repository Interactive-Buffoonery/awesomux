import AwesoMuxTestSupport
import Foundation
import Testing
@testable import AwesoMuxCore
@testable import awesoMux

extension RemoteMarkdownReferenceTests {
    @Test func titleAndSubmittedTargetCannotRetargetDeclaredPane() throws {
        let reference = try #require(
            RemoteMarkdownReference.make(
                payload: "/repo/README.md",
                pane: remotePane(
                    title: "mallory@spoofed:/private",
                    remoteHost: "spoofed",
                    remoteSSHTarget: "submitted-target"
                )
            ))

        #expect(reference.sshTarget == "my-purple")
        #expect(reference.remotePath == "/repo/README.md")
    }

    @Test func localPaneWithRemotePresentationCannotFetch() {
        let pane = TerminalPane(
            title: "alice@devbox:/repo",
            workingDirectory: "/local",
            remoteHost: "devbox",
            remoteSSHTarget: "devbox",
            liveTerminalTitle: "alice@devbox:/repo",
            executionPlan: .local
        )

        #expect(RemoteMarkdownReference.make(payload: "/repo/README.md", pane: pane) == nil)
    }

    @Test(
        "payload paths require a safe remote directory and supported normalized path",
        arguments: [
            "absoluteRemoteMarkdownStripsTrailingSentencePeriod", "relativeRemoteMarkdownUsesReportedRemoteDirectory",
            "relativeRemoteMarkdownStripsSourceLocationSuffixesBeforeSchemeDetection", "relativeRemoteMarkdownIgnoresTitleDirectory",
            "relativeRemoteMarkdownRejectsInvalidReportedDirectories", "relativeRemoteMarkdownNormalizesWithoutEscapingTildeRoot",
            "remoteMarkdownRejectsUnsafeOrUnsupportedPaths", "fileURLPayloadUsesRemotePath",
        ])
    func payloadPathGate(scenario: String) async throws {
        switch scenario {
        case "absoluteRemoteMarkdownStripsTrailingSentencePeriod":
            try await checkAbsoluteRemoteMarkdownStripsTrailingSentencePeriod()
        case "relativeRemoteMarkdownUsesReportedRemoteDirectory":
            try await checkRelativeRemoteMarkdownUsesReportedRemoteDirectory()
        case "relativeRemoteMarkdownStripsSourceLocationSuffixesBeforeSchemeDetection":
            try await checkRelativeRemoteMarkdownStripsSourceLocationSuffixesBeforeSchemeDetection()
        case "relativeRemoteMarkdownIgnoresTitleDirectory":
            let pane = remotePane(title: "alice@devbox:~/repo")
            #expect(RemoteMarkdownReference.make(payload: "docs/plan.md", pane: pane) == nil)
        case "relativeRemoteMarkdownRejectsInvalidReportedDirectories":
            try await checkRelativeRemoteMarkdownRejectsInvalidReportedDirectories()
        case "relativeRemoteMarkdownNormalizesWithoutEscapingTildeRoot":
            try await checkRelativeRemoteMarkdownNormalizesWithoutEscapingTildeRoot()
        case "remoteMarkdownRejectsUnsafeOrUnsupportedPaths":
            let pane = remotePane()
            #expect(RemoteMarkdownReference.make(payload: "/repo/script.sh", pane: pane) == nil)
            #expect(RemoteMarkdownReference.make(payload: "/repo/e\u{202E}vil.md", pane: pane) == nil)
            #expect(RemoteMarkdownReference.make(payload: "~other/notes.md", pane: pane) == nil)
        case "fileURLPayloadUsesRemotePath":
            try await checkFileURLPayloadUsesRemotePath()
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }

    private func checkAbsoluteRemoteMarkdownStripsTrailingSentencePeriod() async throws {
        #expect(RemoteMarkdownReference.isPotentialPayload("/repo/README.md."))
        let reference = try #require(
            RemoteMarkdownReference.make(
                payload: "/repo/README.md.",
                pane: remotePane()
            ))
        #expect(reference.remotePath == "/repo/README.md")
    }

    private func checkRelativeRemoteMarkdownUsesReportedRemoteDirectory() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(
                payload: "docs/plan.md",
                pane: remotePane(remoteWorkingDirectory: "~/repo")
            ))

        #expect(reference.remotePath == "~/repo/docs/plan.md")
    }

    private func checkRelativeRemoteMarkdownStripsSourceLocationSuffixesBeforeSchemeDetection() async throws {
        for payload in ["README.md:12", "docs/readme.md:12:5", "docs/readme.md#anchor"] {
            #expect(RemoteMarkdownReference.isPotentialPayload(payload))
        }

        let lineReference = try #require(
            RemoteMarkdownReference.make(
                payload: "README.md:12",
                pane: remotePane(remoteWorkingDirectory: "/srv/project")
            )
        )
        #expect(lineReference.remotePath == "/srv/project/README.md")

        let anchorReference = try #require(
            RemoteMarkdownReference.make(
                payload: "docs/readme.md#anchor",
                pane: remotePane(remoteWorkingDirectory: "/srv/project")
            )
        )
        #expect(anchorReference.remotePath == "/srv/project/docs/readme.md")
    }

    private func checkRelativeRemoteMarkdownRejectsInvalidReportedDirectories() async throws {
        for directory in [nil, "repo", "~other/repo", ""] as [String?] {
            #expect(
                RemoteMarkdownReference.make(
                    payload: "docs/plan.md",
                    pane: remotePane(remoteWorkingDirectory: directory)
                ) == nil)
        }
    }

    private func checkRelativeRemoteMarkdownNormalizesWithoutEscapingTildeRoot() async throws {
        let normalized = try #require(
            RemoteMarkdownReference.make(
                payload: "docs/../plan.md",
                pane: remotePane(remoteWorkingDirectory: "~/repo")
            ))
        #expect(normalized.remotePath == "~/repo/plan.md")

        #expect(
            RemoteMarkdownReference.make(
                payload: "../../plan.md",
                pane: remotePane(remoteWorkingDirectory: "~/repo")
            ) == nil)
    }

    private func checkFileURLPayloadUsesRemotePath() async throws {
        let reference = try #require(
            RemoteMarkdownReference.make(
                payload: "file:///repo/docs/plan.markdown",
                pane: remotePane()
            ))
        #expect(reference.remotePath == "/repo/docs/plan.markdown")
    }

    @Test(
        "document destinations stay within the source directory",
        arguments: [
            "markdownDestinationResolvesAgainstSourceDocumentDirectory", "markdownDestinationCannotEscapeSourceDirectory",
            "markdownDestinationRejectsQueryAndSupportsTildeSource",
        ])
    func destinations(scenario: String) async throws {
        switch scenario {
        case "markdownDestinationResolvesAgainstSourceDocumentDirectory":
            try await checkMarkdownDestinationResolvesAgainstSourceDocumentDirectory()
        case "markdownDestinationCannotEscapeSourceDirectory":
            try await checkMarkdownDestinationCannotEscapeSourceDirectory()
        case "markdownDestinationRejectsQueryAndSupportsTildeSource":
            try await checkMarkdownDestinationRejectsQueryAndSupportsTildeSource()
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }

    private func checkMarkdownDestinationResolvesAgainstSourceDocumentDirectory() async throws {
        let source = ResourceIdentity(
            location: .remote(RemoteTarget(parsing: "my-purple")!),
            path: ResourcePath(rawValue: "/repo/docs/README.md")
        )
        let reference = try #require(
            RemoteMarkdownReference.make(
                markdownDestination: "guide.md#install",
                relativeTo: source
            )
        )
        #expect(reference.remotePath == "/repo/docs/guide.md")
        #expect(reference.sshTarget == "my-purple")
        #expect(reference.identity.location == source.location)
    }

    private func checkMarkdownDestinationCannotEscapeSourceDirectory() async throws {
        let source = ResourceIdentity(
            location: .remote(RemoteTarget(parsing: "my-purple")!),
            path: ResourcePath(rawValue: "/repo/docs/README.md")
        )
        #expect(
            RemoteMarkdownReference.make(
                markdownDestination: "../secret.md",
                relativeTo: source
            ) == nil
        )
    }

    private func checkMarkdownDestinationRejectsQueryAndSupportsTildeSource() async throws {
        let source = ResourceIdentity(
            location: .remote(RemoteTarget(parsing: "alice@my-purple")!),
            path: ResourcePath(rawValue: "~/repo/docs/README.md")
        )
        #expect(
            RemoteMarkdownReference.make(
                markdownDestination: "guide.md?raw=1",
                relativeTo: source
            ) == nil
        )
        let reference = try #require(
            RemoteMarkdownReference.make(
                markdownDestination: "guide.md",
                relativeTo: source
            )
        )
        #expect(reference.remotePath == "~/repo/docs/guide.md")
        #expect(reference.sshTarget == "alice@my-purple")

        let link = try #require(
            RemoteMarkdownReference.linkURL(
                forMarkdownDestination: "guide.md",
                relativeTo: source
            )
        )
        #expect(link.scheme == RemoteMarkdownReference.remoteMarkdownLinkScheme)

        let reopened = try #require(
            RemoteMarkdownReference.make(openedLinkURL: link, relativeTo: source)
        )
        #expect(reopened.remotePath == "~/repo/docs/guide.md")
    }

    @Test(
        "opened links normalize containment and round trip remote identities",
        arguments: [
            "openedLinkURLAcceptsContainedAbsolutePath", "openedLinkURLRejectsCraftedParentTraversalUnderPrefix",
        ])
    func openedLinks(scenario: String) async throws {
        switch scenario {
        case "openedLinkURLAcceptsContainedAbsolutePath":
            let source = ResourceIdentity(
                location: .remote(RemoteTarget(parsing: "my-purple")!),
                path: ResourcePath(rawValue: "/repo/docs/README.md")
            )
            let link = URL(fileURLWithPath: "/repo/docs/sibling.md")
            let reference = try #require(
                RemoteMarkdownReference.make(openedLinkURL: link, relativeTo: source)
            )
            #expect(reference.remotePath == "/repo/docs/sibling.md")
            #expect(reference.sshTarget == "my-purple")
        case "openedLinkURLRejectsCraftedParentTraversalUnderPrefix":
            let absoluteSource = ResourceIdentity(
                location: .remote(RemoteTarget(parsing: "my-purple")!),
                path: ResourcePath(rawValue: "/repo/docs/README.md")
            )
            let tildeSource = ResourceIdentity(
                location: .remote(RemoteTarget(parsing: "my-purple")!),
                path: ResourcePath(rawValue: "~/repo/docs/README.md")
            )

            // Raw prefix would match `…/docs/../secret.md`; normalize must collapse
            // first so containment sees `/repo/secret.md` / `~/repo/secret.md`.
            let craftedFile = try #require(URL(string: "file:///repo/docs/../secret.md"))
            #expect(
                RemoteMarkdownReference.make(
                    openedLinkURL: craftedFile,
                    relativeTo: absoluteSource
                ) == nil
            )

            var tildeComponents = URLComponents()
            tildeComponents.scheme = RemoteMarkdownReference.remoteMarkdownLinkScheme
            tildeComponents.percentEncodedPath = "/~/repo/docs/../secret.md"
            let craftedTilde = try #require(tildeComponents.url)
            #expect(
                RemoteMarkdownReference.make(
                    openedLinkURL: craftedTilde,
                    relativeTo: tildeSource
                ) == nil
            )

            // Contained normalization after the same walk still opens.
            let containedFile = try #require(URL(string: "file:///repo/docs/nested/../sibling.md"))
            let contained = try #require(
                RemoteMarkdownReference.make(
                    openedLinkURL: containedFile,
                    relativeTo: absoluteSource
                )
            )
            #expect(contained.remotePath == "/repo/docs/sibling.md")
        default: Issue.record("Unknown scenario: \(scenario)")
        }
    }
}
