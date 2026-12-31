import CryptoKit
import Foundation

extension ForgeClient {
    struct ReadPolicy: Sendable {
        let optionalDetail: Bool
        let maximumAge: TimeInterval
    }
    func read(
        _ key: ReadKey, credential: Credentials, account: ForgeAccount, context: RequestContext, policy: ReadPolicy
    ) async throws -> Data {
        let optionalDetail = policy.optionalDetail
        let maximumAge = policy.maximumAge
        let action = context.action
        let resource = context.resource
        var request = key.representation
        let prior = cache[key]
        // Another owner may have finished between the initial miss and registration.
        if let prior, prior.readAt.duration(to: .now) < .seconds(maximumAge) { return prior.body }
        request.setValue(prior?.etag, forHTTPHeaderField: "If-None-Match")
        activeReadProfiles[action] = key.profile.id
        defer { activeReadProfiles[action] = nil }
        let response = try await send(
            request, profile: key.profile, credential: credential, account: account, context: context, generation: key.generation,
            optionalDetail: optionalDetail
        )
        try Task.checkCancellation()
        guard activeReadProfiles[action] != nil else { throw CancellationError() }
        let body: Data
        if response.status == 304, let prior {
            body = prior.body
        } else {
            body = try Self.successBody(response)
        }
        let etag = request.httpMethod == "GET" ? response.headers["etag"] ?? (response.status == 304 ? prior?.etag : nil) : nil
        retain(CachedRead(body: body, etag: etag, readAt: .now, resource: resource), for: key)
        return body
    }

    func send(
        _ prepared: URLRequest, profile: SourceControlProfile, credential: Credentials, account: ForgeAccount?,
        context: RequestContext, identity: Bool = false, generation: UUID? = nil, optionalDetail: Bool = false,
        mutation: Bool = false
    ) async throws -> ForgeHTTPResponse {
        let response = try await self.budgeted(
            profile, account: account.map { String($0.id) }, context: context,
            optionalDetail: optionalDetail, quotaResource: prepared.url == profile.graphQLURL ? .graphql : .core,
            bootstrapAccount: identity && account == nil ? profile.expectedAccount.map { String($0.id) } : nil
        ) {
            try Task.checkCancellation()
            if identity {
                try await self.requireObserved(profile, credential: credential)
            } else {
                try await self.requireIdentity(profile, credential: credential, generation: generation)
            }
            var request = prepared
            request.setValue("Bearer " + credential.token, forHTTPHeaderField: "Authorization")
            do {
                let response = try await ForgeHTTPTransport.send(request, proxy: profile.proxy, protocolClasses: self.protocolClasses)
                let feedback = response.budgetFeedback(graphQL: prepared.url == profile.graphQLURL, identity: identity)
                if mutation, response.ambiguousMutationThrottle {
                    return ForgeBudgetResult<ForgeHTTPResponse>(
                        result: .failure(ForgeMutationDispatchError.ambiguousThrottle), feedback: feedback
                    )
                }
                return ForgeBudgetResult(value: response, feedback: feedback)
            } catch ForgeError.offline {
                return ForgeBudgetResult(result: .failure(ForgeError.offline), feedback: .transportFailure(offline: true))
            } catch let error as ForgeHTTPTransport.OversizedResponse {
                return ForgeBudgetResult(result: .failure(ForgeError.responseTooLarge), feedback: error.feedback)
            } catch ForgeError.transportFailure {
                return ForgeBudgetResult(result: .failure(ForgeError.transportFailure), feedback: .transportFailure(offline: false))
            }
        }
        if response.status == 401 {
            if observedCredentials[profile] == credential.digest {
                authFailed.insert(profile)
                await revoke(profile)
            }
            throw ForgeError.authenticationRequired
        }
        do {
            if identity {
                try await requireObserved(profile, credential: credential)
            } else {
                try await requireIdentity(profile, credential: credential, generation: generation)
            }
        } catch {
            guard !mutation else { throw ForgeMutationDispatchError.identityLostAfterDispatch }
            throw error
        }
        return response
    }
}

extension ForgeClient {
    func budgeted<Value: Sendable>(
        _ profile: SourceControlProfile, account: String?, context: RequestContext,
        countsHTTP: Bool = true, optionalDetail: Bool = false,
        quotaResource: ForgeQuotaResource? = nil, bootstrapAccount: String? = nil,
        operation: @escaping @Sendable () async throws -> ForgeBudgetResult<Value>
    ) async throws -> Value {
        do {
            return try await budget.perform(
                host: profile.host, account: account, resource: context.resource, automatic: context.intent == .automatic,
                optional: optionalDetail, action: context.action, countsHTTP: countsHTTP,
                quotaResource: quotaResource, bootstrapAccount: bootstrapAccount, operation: operation
            )
        } catch ForgeBudgetError.paused(let reason, let until) {
            throw ForgeError.paused(reason, until: until)
        }
    }

    static func representationResource(_ request: URLRequest) -> String {
        let method = request.httpMethod ?? ""
        let destination = request.url?.absoluteString ?? ""
        var digest = SHA256()
        digest.update(data: Data("\(method) \(destination)\n".utf8))
        if let body = request.httpBody { digest.update(data: body) }
        return digest.finalize().description
    }

    static func successBody(_ response: ForgeHTTPResponse) throws -> Data {
        switch response.status {
        case 200...299:
            if response.secondaryThrottle { throw ForgeError.providerStatus(429) }
            return response.body
        case 403: throw ForgeError.forbidden
        case 404: throw ForgeError.notFound
        case 405, 415, 501: throw ForgeError.unsupported
        default: throw ForgeError.providerStatus(response.status)
        }
    }

    func requireCurrent(_ profile: SourceControlProfile) async throws {
        try Task.checkCancellation()
        guard await profileIsCurrent(profile) else {
            identities.removeValue(forKey: profile)
            observedCredentials.removeValue(forKey: profile)
            for key in Array(cache.keys) where key.profile == profile { remove(key) }
            throw ForgeError.profileChanged
        }
    }

    func requireObserved(_ profile: SourceControlProfile, credential: Credentials) async throws {
        try await requireCurrent(profile)
        guard observedCredentials[profile] == credential.digest else { throw ForgeError.profileChanged }
    }

    @discardableResult
    func requireIdentity(
        _ profile: SourceControlProfile, credential: Credentials, generation: UUID? = nil
    ) async throws -> UUID {
        try await requireObserved(profile, credential: credential)
        guard blocked[profile.id] != profile else { throw ForgeError.accountMismatch }
        guard let identity = identities[profile], identity.digest == credential.digest,
            generation == nil || identity.generation == generation,
            let expected = profile.expectedAccount, Self.matches(identity.account, expected)
        else { throw ForgeError.profileChanged }
        return identity.generation
    }

    func revoke(_ profile: SourceControlProfile, mismatched: Bool = false) async {
        let removed = identities.removeValue(forKey: profile) != nil
        if mismatched { blocked[profile.id] = profile }
        let keys = cache.keys.filter { $0.profile == profile }
        for key in keys { remove(key) }
        // /user and the failing operation may be current subscribers, so only
        // invalidate their published state here. They recheck identity on return.
        if removed || !keys.isEmpty || mismatched {
            await MainActor.run {
                NotificationCenter.default.post(name: Self.identityDidChange, object: profile.id)
            }
        }
    }

    static func matches(_ lhs: ForgeAccount, _ rhs: ForgeAccount) -> Bool {
        lhs.id == rhs.id && lhs.login.caseInsensitiveCompare(rhs.login) == .orderedSame
    }

    private func retain(_ entry: CachedRead, for key: ReadKey) {
        remove(key)
        while cachedBytes + entry.body.count > 8 * 1024 * 1024 || cache.count >= 32 {
            guard let oldest = cache.min(by: { $0.value.readAt < $1.value.readAt }) else { break }
            remove(oldest.key)
        }
        cache[key] = entry
        cachedBytes += entry.body.count
    }

    func remove(_ key: ReadKey) {
        if let saved = cache.removeValue(forKey: key) { cachedBytes -= saved.body.count }
    }
}
