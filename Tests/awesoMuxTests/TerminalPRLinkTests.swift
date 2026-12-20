import Foundation
import Testing

@testable import awesoMux

@MainActor
struct TerminalPRLinkTests {
    @Test func explicitLinksStayOnTheVerifiedHostAndRepository() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profiles = SourceControlProfiles(supportDirectory: directory)
        var profile = SourceControlProfile(name: "Work", host: "forge.example:8443")
        try profiles.save(profile, replacing: nil)
        let url = try #require(URL(string: "https://forge.example:8443/Team/Project/pull/42"))
        let link = try #require(TerminalPRLink(url, profiles: profiles))
        #expect(link.identity(in: profiles) == nil)
        let saved = try #require(profiles.profiles.first { $0.id == profile.id })
        _ = try profiles.bindAccount(ForgeAccount(id: 5, login: "reader"), to: saved)
        #expect(link.identity(in: profiles)?.webURL.absoluteString == "https://forge.example:8443/team/project/pull/42")
        for unsafe in [
            "https://forge.example/Team/Project/pull/42", "https://evil@forge.example:8443/Team/Project/pull/42",
            "https://forge.example:8443/Team%2FProject/pull/42", "https://forge.example:8443/Team/Project/pull/42/files",
        ] {
            let other = try #require(URL(string: unsafe))
            #expect(TerminalPRLink(other, profiles: profiles) == nil)
        }
        profile.id = UUID()
        profile.name = "Second"
        try profiles.save(profile, replacing: nil)
        #expect(link.identity(in: profiles) == nil)
    }
}
