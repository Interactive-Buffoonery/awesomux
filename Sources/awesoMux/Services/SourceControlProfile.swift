import Foundation

struct ForgeAccount: Codable, Hashable, Sendable {
    let id: Int
    let login: String
}

struct ForgeRepository: Hashable, Sendable {
    let profile: SourceControlProfile
    let slug: String
}

struct SourceControlProfile: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var revision = UUID()
    var name = ""
    var host = "github.com"
    var expectedAccount: ForgeAccount?
    var automatic = false
    var proxy: URL?
    var executable = SourceControlProfile.defaultExecutable
    var configDirectory: String?
    var mappings: [RemoteMapping] = []
    var allowsInitialAccountBinding = false

    struct RemoteMapping: Codable, Hashable, Sendable, Identifiable {
        var id = UUID()
        var remote = ""
        var repository = ""
    }

    private static let cliPaths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]

    static var defaultExecutable: String {
        cliPaths.first { approvedExecutable(at: $0) != nil } ?? cliPaths[0]
    }

    var apiBaseURL: URL {
        URL(string: cloudAPIHost.map { "https://\($0)" } ?? "https://\(host)/api/v3")!
    }

    var graphQLURL: URL {
        URL(string: cloudAPIHost.map { "https://\($0)/graphql" } ?? "https://\(host)/api/graphql")!
    }

    var apiHost: String { cloudAPIHost ?? host }

    private var cloudAPIHost: String? {
        if host == "github.com" { return "api.github.com" }
        if host.hasSuffix(".ghe.com"), host.split(separator: ".").count == 3 {
            return "api.\(host)"
        }
        return nil
    }

    var approvedExecutable: URL? {
        Self.approvedExecutable(at: executable)
    }

    private static func approvedExecutable(at path: String) -> URL? {
        let url = URL(fileURLWithPath: path)
        guard path.hasPrefix("/"),
            ["gh", "gha"].contains(url.lastPathComponent),
            FileManager.default.isExecutableFile(atPath: path),
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                || (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
            let file = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 4) else { return nil }
        let magic: Set<Data> = [
            Data([0xCF, 0xFA, 0xED, 0xFE]), Data([0xFE, 0xED, 0xFA, 0xCF]),
            Data([0xCA, 0xFE, 0xBA, 0xBE]), Data([0xCA, 0xFE, 0xBA, 0xBF]),
        ]
        return magic.contains(header) ? url : nil
    }

    func scrubbedEnvironment() -> [String: String] {
        var environment = [
            "HOME": NSHomeDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "GH_HOST": host,
            "GH_PROMPT_DISABLED": "1",
            "GH_NO_UPDATE_NOTIFIER": "1",
            "GH_NO_EXTENSION_UPDATE_NOTIFIER": "1",
            "GH_NO_NOTICES": "1",
        ]
        environment["GH_CONFIG_DIR"] = configDirectory
        if let proxy {
            environment["HTTP_PROXY"] = proxy.absoluteString
            environment["HTTPS_PROXY"] = proxy.absoluteString
        }
        return environment
    }
}

struct SourceControlRemote: Hashable {
    let host: String
    let slug: String
    let scheme: String

    init?(_ remote: String) {
        let remote = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlText =
            if remote.contains("://") {
                remote
            } else if let separator = remote.firstIndex(of: ":"), !remote[..<separator].contains("/") {
                "ssh://\(remote[..<separator])/\(remote[remote.index(after: separator)...])"
            } else {
                ""
            }
        guard let url = URLComponents(string: urlText),
            let scheme = url.scheme?.lowercased(), ["https", "http", "ssh", "git"].contains(scheme),
            url.query == nil, url.fragment == nil,
            let urlHost = url.host,
            let host = Self.normalizedHost(urlHost + (url.port.map { ":\($0)" } ?? "")),
            url.percentEncodedPath.hasPrefix("/")
        else { return nil }
        var path = String(url.percentEncodedPath.dropFirst())
        if path.hasSuffix("/") { path.removeLast() }
        if path.lowercased().hasSuffix(".git") { path.removeLast(4) }
        guard let slug = Self.normalizedSlug(path) else { return nil }
        if (scheme == "https" && url.port == 443) || (scheme == "ssh" && url.port == 22) {
            self.host = urlHost.lowercased()
        } else {
            self.host = host
        }
        self.slug = slug
        self.scheme = scheme
    }

    static func normalizedHost(_ host: String) -> String? {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        guard let name = parts.first, name.utf8.count <= 253, parts.count <= 2 else { return nil }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard
            labels.allSatisfy({
                $0.range(of: "^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\z", options: .regularExpression) != nil
            })
        else { return nil }
        guard parts.count == 2 else { return String(name) }
        guard parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
            let port = Int(parts[1]), (1...65_535).contains(port)
        else { return nil }
        return "\(name):\(port)"
    }

    static func normalizedSlug(_ slug: String) -> String? {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
            parts.allSatisfy({
                $0 != "." && $0 != ".."
                    && $0.range(of: "^[a-zA-Z0-9_.-]{1,100}\\z", options: .regularExpression) != nil
            })
        else { return nil }
        return slug.lowercased()
    }
}
