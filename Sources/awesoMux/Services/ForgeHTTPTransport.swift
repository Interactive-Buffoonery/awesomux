import Foundation
import Network

struct ForgeHTTPResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    func budgetFeedback(graphQL: Bool, identity: Bool) -> ForgeBudgetFeedback {
        let cost = graphQL && status != 304 ? (try? JSONDecoder().decode(GraphQLQuota.self, from: body))?.data.rateLimit.cost : nil
        let account =
            identity && (200...299).contains(status)
            ? (try? JSONDecoder().decode(ForgeAccount.self, from: body))?.id : nil
        return .response(
            status: status, headers: headers,
            secondaryThrottle: isThrottled(includePrimary: headers["x-ratelimit-remaining"].flatMap(Int.init) != 0),
            graphQLCost: cost, verifiedAccountID: account.flatMap { $0 > 0 ? $0 : nil }
        )
    }

    private struct GraphQLQuota: Decodable {
        let data: QuotaPayload
    }

    private struct QuotaPayload: Decodable {
        let rateLimit: RateLimit
    }

    private struct RateLimit: Decodable {
        let cost: Int
    }

    var ambiguousMutationThrottle: Bool {
        guard status == 200, secondaryThrottle else { return false }
        // A partial GraphQL response can include both a successful write and throttled fields.
        guard body.count <= 64 * 1024,
            let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
            object["data"] == nil || object["data"] is NSNull,
            let errors = object["errors"] as? [[String: Any]], !errors.isEmpty
        else { return true }
        return !errors.allSatisfy { $0["type"] as? String == "RATE_LIMITED" }
    }

    var secondaryThrottle: Bool {
        isThrottled(includePrimary: true)
    }

    // A 429 or RATE_LIMITED with exhausted primary quota only pauses that resource.
    private func isThrottled(includePrimary: Bool) -> Bool {
        guard status == 403 || status == 429 || status == 200 else { return false }
        if (includePrimary && status == 429) || headers["retry-after"] != nil { return true }
        guard body.count <= 64 * 1024,
            let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return false }
        let errors = object["errors"] as? [[String: Any]] ?? []
        if includePrimary, errors.contains(where: { $0["type"] as? String == "RATE_LIMITED" }) { return true }
        let messages = [object["message"] as? String] + errors.map { $0["message"] as? String }
        return messages.compactMap { $0?.lowercased() }.contains {
            $0.contains("secondary rate limit") || $0.contains("abuse detection")
        }
    }
}

enum ForgeHTTPTransport {
    struct OversizedResponse: Error {
        let feedback: ForgeBudgetFeedback
    }

    private static func configuration(
        for request: URLRequest, proxy: URL?, protocolClasses: [AnyClass]
    ) throws -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        if !protocolClasses.isEmpty { config.protocolClasses = protocolClasses }
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let proxy {
            // URLSession can connect directly to local addresses even with failover disabled.
            var address = in_addr()
            guard let destination = request.url?.host?.lowercased(), !destination.isEmpty,
                destination != "localhost", !destination.contains(":"), inet_aton(destination, &address) == 0,
                let host = proxy.host, let scheme = proxy.scheme?.lowercased(), ["http", "https", "socks5"].contains(scheme),
                proxy.user == nil, proxy.password == nil,
                let number = UInt16(exactly: proxy.port ?? (scheme == "socks5" ? 1080 : (scheme == "https" ? 443 : 80))),
                let port = NWEndpoint.Port(rawValue: number), number > 0
            else { throw ForgeError.invalidRequest }
            var configuration =
                scheme == "socks5"
                ? ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(host), port: port))
                : ProxyConfiguration(
                    httpCONNECTProxy: .hostPort(host: NWEndpoint.Host(host), port: port),
                    tlsOptions: scheme == "https" ? NWProtocolTLS.Options() : nil
                )
            configuration.allowFailover = false
            config.proxyConfigurations = [configuration]
        } else {
            // An empty legacy dictionary overrides even explicit proxyConfigurations.
            config.connectionProxyDictionary = [:]
        }
        return config
    }

    private static func selectedHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for name in [
            "etag", "retry-after", "x-ratelimit-limit", "x-ratelimit-remaining",
            "x-ratelimit-reset", "x-ratelimit-resource", "x-ratelimit-used",
        ] {
            if let value = response.value(forHTTPHeaderField: name), value.utf8.count <= 1024 {
                headers[name] = value
            }
        }
        return headers
    }
    static func send(
        _ request: URLRequest, proxy: URL?, protocolClasses: [AnyClass]
    ) async throws -> ForgeHTTPResponse {
        let config = try configuration(for: request, proxy: proxy, protocolClasses: protocolClasses)
        let session = URLSession(configuration: config, delegate: Delegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(for: request)
            let maximumBytes = 2 * 1024 * 1024
            guard let response = response as? HTTPURLResponse, response.url == request.url else {
                throw ForgeError.transportFailure
            }
            let headers = selectedHeaders(response)
            // Authentication failure is authoritative even if its body exceeds the read limit.
            if response.statusCode == 401 {
                return ForgeHTTPResponse(status: 401, headers: headers, body: Data())
            }
            func oversized() -> OversizedResponse {
                let metadata = ForgeHTTPResponse(status: response.statusCode, headers: headers, body: Data())
                return OversizedResponse(feedback: metadata.budgetFeedback(graphQL: false, identity: false))
            }
            guard response.expectedContentLength <= maximumBytes else { throw oversized() }
            var body = Data()
            if response.expectedContentLength > 0 {
                body.reserveCapacity(Int(response.expectedContentLength))
            }
            for try await byte in stream {
                guard body.count < maximumBytes else { throw oversized() }
                body.append(byte)
            }
            return ForgeHTTPResponse(status: response.statusCode, headers: headers, body: body)
        } catch let error as OversizedResponse {
            throw error
        } catch let error as ForgeError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw (error as? URLError)?.code == .notConnectedToInternet ? ForgeError.offline : ForgeError.transportFailure
        }
    }

    private final class Delegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let isTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(isTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let isTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(isTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }
}
