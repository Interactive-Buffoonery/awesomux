import Foundation

enum ForgeIntent: Sendable {
    case automatic
    case explicit
}

enum ForgeError: Error, Sendable {
    case invalidRequest
    case profileChanged
    case authenticationRequired
    case accountMismatch
    case forbidden
    case notFound
    case unsupported
    case responseTooLarge
    case offline
    case transportFailure
    case providerStatus(Int)
    case automaticDisabled
    case paused(ForgeBudgetPauseReason, until: Date?)
}

struct ForgeRequest: Sendable {
    private enum Endpoint: Sendable {
        case rest(path: String, query: [URLQueryItem], method: String, body: Data?)
        case graphQL(document: String, variables: Data)
    }

    private let endpoint: Endpoint
    let isMutation: Bool
    let resourceKey: String?
    let minimumAge: TimeInterval
    let optionalDetail: Bool

    static func rest(
        path: String, query: [URLQueryItem] = [], method: String = "GET",
        body: Data? = nil, resourceKey: String? = nil, minimumAge: TimeInterval = 0, optionalDetail: Bool = false
    ) -> Self {
        Self(
            endpoint: .rest(path: path, query: query, method: method, body: body),
            isMutation: method != "GET", resourceKey: resourceKey, minimumAge: minimumAge, optionalDetail: optionalDetail)
    }

    static func graphQL(
        document: String, variables: Data, mutation: Bool = false,
        resourceKey: String? = nil, minimumAge: TimeInterval = 0, optionalDetail: Bool = false
    ) -> Self {
        Self(
            endpoint: .graphQL(document: document, variables: variables),
            isMutation: mutation, resourceKey: resourceKey, minimumAge: minimumAge, optionalDetail: optionalDetail)
    }

    private static func isValidPath(_ path: String) -> Bool {
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return
            path.hasPrefix("/") && path.utf8.count <= 2048
            && segments.allSatisfy { segment in
                !segment.isEmpty && segment != "." && segment != ".." && segment.utf8.allSatisfy { Self.pathBytes.contains($0) }
            }
    }
    func prepare(for profile: SourceControlProfile) throws -> URLRequest {
        guard SourceControlRemote.normalizedHost(profile.host) == profile.host,
            minimumAge.isFinite, minimumAge >= 0
        else { throw ForgeError.invalidRequest }
        let url: URL
        let method: String
        let body: Data?
        switch endpoint {
        case .rest(let path, let query, let verb, let payload):
            guard Self.isValidPath(path), ["GET", "POST", "PATCH", "PUT", "DELETE"].contains(verb),
                verb != "GET" || payload == nil,
                (payload?.count ?? 0) <= 512 * 1024,
                var components = URLComponents(url: profile.apiBaseURL, resolvingAgainstBaseURL: false)
            else { throw ForgeError.invalidRequest }
            components.path += path
            components.queryItems = query.isEmpty ? nil : query
            // Form-style query decoders otherwise read a literal plus in a branch as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let destination = components.url, destination.absoluteString.utf8.count <= 8192 else {
                throw ForgeError.invalidRequest
            }
            url = destination
            method = verb
            body = payload

        case .graphQL(let document, let variables):
            let query = document.trimmingCharacters(in: .whitespacesAndNewlines)
            let operation = query.prefix(while: { $0.isASCII && $0.isLetter })
            let validOperation = isMutation ? operation == "mutation" : operation == "query" || query.hasPrefix("{")
            guard validOperation, query.utf8.count <= 128 * 1024, variables.count <= 128 * 1024,
                let fields = try? JSONSerialization.jsonObject(with: variables) as? [String: Any]
            else { throw ForgeError.invalidRequest }
            url = profile.graphQLURL
            method = "POST"
            body = try JSONSerialization.data(withJSONObject: ["query": query, "variables": fields], options: .sortedKeys)
        }

        guard let destination = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let authority = URLComponents(string: "https://" + profile.apiHost),
            destination.scheme == "https", destination.host == authority.host, destination.port == authority.port,
            destination.user == nil, destination.password == nil, destination.fragment == nil
        else { throw ForgeError.invalidRequest }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("awesoMux", forHTTPHeaderField: "User-Agent")
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static let pathBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
}
