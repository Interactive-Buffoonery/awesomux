import Darwin
import Foundation
import Observation

@MainActor
@Observable
final class SourceControlProfiles {
    static let shared = SourceControlProfiles()
    static let didChange = Notification.Name("SourceControlProfilesDidChange")

    private struct Catalog: Codable {
        let version: Int
        let profiles: [SourceControlProfile]
    }

    let fileURL: URL
    private(set) var profiles: [SourceControlProfile] = []
    private(set) var generation = UUID()
    private(set) var loadError: SourceControlProfileError?

    init(supportDirectory: URL = SessionPersistence.supportDirectoryURL) {
        fileURL = supportDirectory.appendingPathComponent("source-control-profiles.json")
        do {
            let data = try Data(contentsOf: fileURL)
            let catalog = try JSONDecoder().decode(Catalog.self, from: data)
            guard catalog.version == 1, Set(catalog.profiles.map(\.id)).count == catalog.profiles.count else {
                throw SourceControlProfileError.unreadableCatalog
            }
            profiles = try catalog.profiles.map { try Self.validated($0) }
        } catch CocoaError.fileReadNoSuchFile {
            profiles = [
                SourceControlProfile(
                    id: UUID(uuidString: "56978D13-A73E-49B2-9B19-874ED54ED38D")!,
                    name: "GitHub.com",
                    allowsInitialAccountBinding: true
                )
            ]
        } catch {
            loadError = .unreadableCatalog
        }
    }

    func resolve(remote: String) throws -> ForgeRepository {
        if let loadError { throw loadError }
        guard let remote = SourceControlRemote(remote) else { throw SourceControlProfileError.invalidRemote }
        let overrides = profiles.flatMap { profile in
            profile.mappings.compactMap { mapping -> ForgeRepository? in
                guard let source = SourceControlRemote(mapping.remote),
                    source.host == remote.host, source.slug == remote.slug
                else { return nil }
                return ForgeRepository(profile: profile, slug: mapping.repository)
            }
        }
        let matches =
            overrides.isEmpty
            ? profiles.filter { $0.host == remote.host }.map { ForgeRepository(profile: $0, slug: remote.slug) }
            : overrides
        guard matches.count <= 1 else { throw SourceControlProfileError.ambiguousRemote }
        guard let match = matches.first else { throw SourceControlProfileError.unmatchedRemote }
        return match
    }

    func isCurrent(_ profile: SourceControlProfile) -> Bool {
        profiles.contains(profile)
    }

    func save(_ draft: SourceControlProfile, replacing original: SourceControlProfile?) throws {
        if let original {
            guard draft.id == original.id, isCurrent(original) else {
                throw SourceControlProfileError.changed
            }
        } else if profiles.contains(where: { $0.id == draft.id }) {
            throw SourceControlProfileError.changed
        }
        var profile = try Self.validated(draft)
        if original != nil, profile == original { return }
        var previousConfiguration = original
        previousConfiguration?.name = profile.name
        previousConfiguration?.automatic = profile.automatic
        if original == nil || previousConfiguration != profile {
            profile.expectedAccount = nil
            profile.allowsInitialAccountBinding = false
        }
        profile.revision = UUID()
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == profile.id }) {
            updated[index] = profile
        } else {
            updated.append(profile)
        }
        try persist(updated)
    }

    func bindInitialAccount(_ account: ForgeAccount, to profile: SourceControlProfile) throws -> SourceControlProfile {
        guard profile.allowsInitialAccountBinding, profile.host == "github.com", profile.expectedAccount == nil else {
            throw SourceControlProfileError.changed
        }
        return try bindAccount(account, to: profile)
    }

    @discardableResult
    func bindAccount(_ account: ForgeAccount, to profile: SourceControlProfile) throws -> SourceControlProfile {
        guard let index = profiles.firstIndex(of: profile) else { throw SourceControlProfileError.changed }
        if profile.expectedAccount == account { return profile }
        var updated = profiles
        updated[index].expectedAccount = account
        updated[index].allowsInitialAccountBinding = false
        updated[index].revision = UUID()
        try persist(updated)
        return updated[index]
    }

    func remove(_ profile: SourceControlProfile) throws {
        guard isCurrent(profile) else { throw SourceControlProfileError.changed }
        try persist(profiles.filter { $0.id != profile.id })
    }

    private func persist(_ updated: [SourceControlProfile]) throws {
        if let loadError { throw loadError }
        do {
            let data = try JSONEncoder().encode(Catalog(version: 1, profiles: updated))
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let temporary = directory.appendingPathComponent(".source-control-\(UUID().uuidString).tmp")
            guard
                FileManager.default.createFile(
                    atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]
                )
            else { throw SourceControlProfileError.saveFailed }
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard rename(temporary.path, fileURL.path) == 0 else { throw SourceControlProfileError.saveFailed }
        } catch {
            throw SourceControlProfileError.saveFailed
        }
        profiles = updated
        generation = UUID()
        NotificationCenter.default.post(name: Self.didChange, object: self)
        Task { await ForgeClient.shared.profilesDidChange(updated) }
    }

    private static func validated(_ draft: SourceControlProfile) throws -> SourceControlProfile {
        var profile = draft
        profile.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !profile.name.isEmpty else { throw SourceControlProfileError.invalidName }
        guard let host = SourceControlRemote.normalizedHost(profile.host) else {
            throw SourceControlProfileError.invalidHost
        }
        profile.host = host.hasSuffix(":443") ? String(host.dropLast(4)) : host
        guard profile.executable.hasPrefix("/"),
            ["gh", "gha"].contains(URL(fileURLWithPath: profile.executable).lastPathComponent)
        else { throw SourceControlProfileError.invalidExecutable }
        if let folder = profile.configDirectory, !folder.hasPrefix("/") {
            throw SourceControlProfileError.invalidConfigDirectory
        }
        if let proxy = profile.proxy {
            guard let parts = URLComponents(url: proxy, resolvingAgainstBaseURL: false),
                let scheme = parts.scheme?.lowercased(), ["http", "https", "socks5"].contains(scheme),
                let host = parts.host, !host.isEmpty,
                parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
                parts.path.isEmpty || parts.path == "/",
                parts.port.map({ (1...65_535).contains($0) }) ?? true
            else { throw SourceControlProfileError.invalidProxy }
        }
        var keys = Set<String>()
        for index in profile.mappings.indices {
            let mapping = profile.mappings[index]
            guard let remote = SourceControlRemote(mapping.remote),
                let slug = SourceControlRemote.normalizedSlug(mapping.repository.trimmingCharacters(in: .whitespacesAndNewlines))
            else { throw SourceControlProfileError.invalidMapping }
            guard keys.insert("\(remote.host)/\(remote.slug)").inserted else {
                throw SourceControlProfileError.invalidMapping
            }
            profile.mappings[index].remote = "\(remote.scheme)://\(remote.host)/\(remote.slug)"
            profile.mappings[index].repository = slug
        }
        return profile
    }
}

enum SourceControlProfileError: LocalizedError {
    case unreadableCatalog, saveFailed, changed
    case invalidName, invalidHost, invalidExecutable, invalidConfigDirectory, invalidProxy, invalidMapping
    case invalidRemote, unmatchedRemote, ambiguousRemote

    var errorDescription: String? {
        switch self {
        case .unreadableCatalog: String(localized: "The Source Control connections could not be loaded.")
        case .saveFailed: String(localized: "The Source Control connections could not be saved.")
        case .changed: String(localized: "This connection changed. Select it again in Settings.")
        case .invalidName: String(localized: "Enter a connection name.")
        case .invalidHost: String(localized: "Enter a host with an optional port.")
        case .invalidExecutable:
            String(localized: "Choose a native gh or gha executable on this Mac. Shell aliases and scripts cannot be used.")
        case .invalidConfigDirectory: String(localized: "Enter an absolute configuration folder path.")
        case .invalidProxy: String(localized: "Enter an HTTP, HTTPS or SOCKS5 proxy URL without credentials.")
        case .invalidMapping: String(localized: "Enter a unique remote and its owner/repository.")
        case .invalidRemote: String(localized: "This Git remote cannot be matched to a Source Control connection.")
        case .unmatchedRemote: String(localized: "No Source Control connection matches this Git remote.")
        case .ambiguousRemote:
            String(localized: "Multiple connections match this Git remote. Set a repository mapping in Source Control settings.")
        }
    }
}
