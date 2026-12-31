import CryptoKit
import Foundation

actor ForgeClient {
    static let shared = ForgeClient()
    nonisolated static let identityDidChange = Notification.Name("ForgeClient.identityDidChange")

    private struct Credentials: Sendable {
        let token: String
        let digest: SHA256.Digest
    }

    private struct Identity {
        let digest: SHA256.Digest
        let account: ForgeAccount
        let generation: UUID
    }

    private struct ReadKey: Hashable, Sendable {
        let profile: SourceControlProfile
        let digest: SHA256.Digest
        let generation: UUID?
        let representation: URLRequest
        let body: Data?
    }

    private struct CachedRead {
        let body: Data
        let etag: String?
        let readAt: ContinuousClock.Instant
        let resource: String
    }

    private let budget: ForgeBudget
    private let profileIsCurrent: @MainActor @Sendable (SourceControlProfile) -> Bool
    private let protocolClasses: [AnyClass]

    init(
        budget: ForgeBudget = .shared,
        profileIsCurrent: @escaping @MainActor @Sendable (SourceControlProfile) -> Bool = {
            SourceControlProfiles.shared.isCurrent($0)
        },
        protocolClasses: [AnyClass] = []
    ) {
        self.budget = budget
        self.profileIsCurrent = profileIsCurrent
        self.protocolClasses = protocolClasses
    }

    private let credentialReads = ForgeSharedWork<SourceControlProfile, Credentials>()
    private let reads = ForgeSharedWork<ReadKey, Data>()
    private var observedCredentials: [SourceControlProfile: SHA256.Digest] = [:]
    private var identities: [SourceControlProfile: Identity] = [:]
    private var blocked: [UUID: SourceControlProfile] = [:]
    private var authFailed: Set<SourceControlProfile> = []
    private var cache: [ReadKey: CachedRead] = [:]
    private var activeReadProfiles: [UUID: UUID] = [:]
    private var cachedBytes = 0

    func test(_ profile: SourceControlProfile) async throws -> ForgeAccount {
        let action = UUID()
        try await requireCurrent(profile)
        let credential = try await credential(for: profile, intent: .explicit, action: action)
        return try await validate(
            profile, credential: credential, intent: .explicit, action: action, force: true, resource: "identity:test",
            canRecover: true)
    }

    func request(_ profile: SourceControlProfile, request: ForgeRequest, intent: ForgeIntent) async throws -> Data {
        try await requestWithIdentity(profile, request: request, intent: intent).data
    }

    func requestWithIdentity(
        _ profile: SourceControlProfile, request: ForgeRequest, intent: ForgeIntent,
        requiredCredentialGeneration: UUID? = nil, fresh: Bool = false
    ) async throws -> (data: Data, credentialGeneration: UUID) {
        try await requireCurrent(profile)
        let prepared = try request.prepare(for: profile)
        let action = UUID()
        guard intent != .automatic || (profile.automatic && !request.isMutation) else {
            throw ForgeError.automaticDisabled
        }
        guard !request.isMutation || requiredCredentialGeneration != nil else { throw ForgeError.invalidRequest }
        let canRecover = intent == .explicit && !request.isMutation
        guard canRecover || blocked[profile.id] != profile else { throw ForgeError.accountMismatch }
        guard intent != .automatic || !authFailed.contains(profile) else { throw ForgeError.authenticationRequired }
        guard let expected = profile.expectedAccount else { throw ForgeError.authenticationRequired }
        let resource = request.resourceKey ?? Self.representationResource(prepared)
        let credential: Credentials
        let account: ForgeAccount
        do {
            credential = try await self.credential(for: profile, intent: intent, action: action)
            account = try await validate(
                profile, credential: credential, intent: intent, action: action, force: request.isMutation,
                resource: request.isMutation ? "identity:" + resource : "identity", canRecover: canRecover
            )
        } catch  where request.isMutation {
            // Failure of the CLI or the separate account lookup cannot be a lost write.
            switch error {
            case ForgeError.authenticationRequired, ForgeError.accountMismatch, ForgeError.profileChanged, ForgeError.paused:
                throw error
            default:
                throw ForgeMutationDispatchError.verificationFailed
            }
        }
        guard Self.matches(account, expected) else { throw ForgeError.accountMismatch }
        let generation = try await requireIdentity(
            profile, credential: credential, generation: requiredCredentialGeneration
        )
        let key = ReadKey(
            profile: profile, digest: credential.digest, generation: generation,
            representation: prepared, body: prepared.httpBody
        )

        if request.isMutation {
            let response = try await send(
                prepared, profile: profile, credential: credential, account: account, intent: intent,
                resource: resource, action: action, generation: generation, mutation: true
            )
            let body = try Self.successBody(response)
            await invalidate(profile.id, resource: request.resourceKey)
            do {
                try await requireIdentity(profile, credential: credential, generation: generation)
            } catch {
                throw ForgeMutationDispatchError.identityLostAfterDispatch
            }
            return (body, generation)
        }

        if fresh {
            let response = try await send(
                prepared, profile: profile, credential: credential, account: account, intent: intent,
                resource: resource, action: action, generation: generation
            )
            try await requireIdentity(profile, credential: credential, generation: generation)
            return (try Self.successBody(response), generation)
        }

        let maximumAge = min(3600, max(10, request.minimumAge))
        if let saved = cache[key], saved.readAt.duration(to: .now) < .seconds(maximumAge) {
            return (saved.body, generation)
        }
        let data = try await reads.perform(key, intent: intent) {
            try await self.read(
                key, credential: credential, account: account, intent: intent, optionalDetail: request.optionalDetail,
                resource: resource, action: action, maximumAge: maximumAge)
        }
        try await requireIdentity(profile, credential: credential, generation: generation)
        return (data, generation)
    }

    func currentCredentialGeneration(for profile: SourceControlProfile) async -> UUID? {
        guard await profileIsCurrent(profile), blocked[profile.id] != profile,
            let identity = identities[profile], identity.digest == observedCredentials[profile],
            let expected = profile.expectedAccount, Self.matches(identity.account, expected)
        else { return nil }
        return identity.generation
    }

    func profilesDidChange(_ updated: [SourceControlProfile]) async {
        let current = Set(await SourceControlProfiles.shared.profiles)
        guard current == Set(updated) else { return }
        for profile in updated where identities[profile] == nil {
            if let previous = identities.first(where: { previous in
                previous.key.id == profile.id && previous.key.host == profile.host
                    && previous.key.expectedAccount != profile.expectedAccount
                    && previous.key.executable == profile.executable
                    && previous.key.configDirectory == profile.configDirectory && previous.key.proxy == profile.proxy
                    && profile.expectedAccount.map { Self.matches($0, previous.value.account) } == true
            }) {
                identities[profile] = previous.value
                observedCredentials[profile] = previous.value.digest
            }
        }
        identities = identities.filter { current.contains($0.key) }
        observedCredentials = observedCredentials.filter { current.contains($0.key) }
        blocked = blocked.filter { current.contains($0.value) }
        authFailed.formIntersection(current)
        for key in Array(cache.keys) where !current.contains(key.profile) { remove(key) }
        await credentialReads.cancel { !current.contains($0) }
        await reads.cancel { !current.contains($0.profile) }
    }

    func invalidate(_ profileID: UUID, resource: String? = nil) async {
        await invalidate(profileID, resources: resource.map { [$0] })
    }

    func invalidate(_ profileID: UUID, resources: Set<String>?) async {
        for key in Array(cache.keys) where key.profile.id == profileID {
            if let entry = cache[key], resources?.contains(entry.resource) != false {
                remove(key)
            }
        }
        // Fence cache publication before yielding to the shared-work actor for cancellation.
        activeReadProfiles = activeReadProfiles.filter { $0.value != profileID }
        await reads.cancel { $0.profile.id == profileID }
    }
}

extension ForgeClient {
    private func credential(for profile: SourceControlProfile, intent: ForgeIntent, action: UUID) async throws -> Credentials {
        do {
            let credential = try await credentialReads.perform(profile, intent: intent) {
                try await self.budgeted(
                    profile, account: profile.expectedAccount.map { String($0.id) }, resource: "credential", intent: intent, action: action,
                    countsHTTP: false
                ) {
                    try await self.requireCurrent(profile)
                    guard let executable = profile.approvedExecutable else { throw ForgeError.authenticationRequired }
                    let runner = BoundedCommandRunner(
                        executableCandidates: [executable.path], timeout: .seconds(5), maxOutputBytes: 4096,
                        environment: profile.scrubbedEnvironment()
                    )
                    let result = await runner.runDetailed(
                        arguments: ["auth", "token", "--hostname", profile.host], inDirectory: "/"
                    )
                    try Task.checkCancellation()
                    guard let bytes = result.completeData else {
                        if case .nonZeroExit = result { throw ForgeError.authenticationRequired }
                        throw ForgeError.transportFailure
                    }
                    guard let output = String(data: bytes, encoding: .utf8) else {
                        throw ForgeError.authenticationRequired
                    }
                    let token = output.trimmingCharacters(in: .newlines)
                    guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                        throw ForgeError.authenticationRequired
                    }
                    let credential = Credentials(token: token, digest: SHA256.hash(data: Data(token.utf8)))
                    try await self.observe(credential, for: profile)
                    return ForgeBudgetResult(value: credential)
                }
            }
            try await requireCurrent(profile)
            guard observedCredentials[profile] == credential.digest else { throw ForgeError.profileChanged }
            return credential
        } catch ForgeError.authenticationRequired {
            authFailed.insert(profile)
            await revoke(profile)
            throw ForgeError.authenticationRequired
        }
    }

    private func observe(_ credential: Credentials, for profile: SourceControlProfile) async throws {
        try await requireCurrent(profile)
        if let previous = observedCredentials.updateValue(credential.digest, forKey: profile),
            previous != credential.digest
        {
            await revoke(profile)
        }
    }

    private func validate(
        _ profile: SourceControlProfile, credential: Credentials, intent: ForgeIntent, action: UUID,
        force: Bool, resource: String = "identity", canRecover: Bool = false
    ) async throws -> ForgeAccount {
        let recovering = blocked[profile.id] == profile
        guard !recovering || canRecover else { throw ForgeError.accountMismatch }
        if !force, !recovering, let existing = identities[profile], existing.digest == credential.digest {
            return existing.account
        }
        let request = try ForgeRequest.rest(path: "/user").prepare(for: profile)
        let key = ReadKey(profile: profile, digest: credential.digest, generation: nil, representation: request, body: nil)
        let knownAccount = identities[profile].flatMap { $0.digest == credential.digest ? $0.account : nil }
        let data = try await reads.perform(key, intent: intent) {
            let response = try await self.send(
                request, profile: profile, credential: credential, account: knownAccount, intent: intent,
                resource: resource, action: action, identity: true
            )
            return try Self.successBody(response)
        }
        guard let account = try? JSONDecoder().decode(ForgeAccount.self, from: data), account.id > 0, !account.login.isEmpty
        else { throw ForgeError.transportFailure }
        try await requireObserved(profile, credential: credential)
        if let expected = profile.expectedAccount, !Self.matches(account, expected) {
            await revoke(profile, mismatched: true)
            try await requireObserved(profile, credential: credential)
            return account
        }
        let prior = identities[profile]
        let generation: UUID
        if let prior, Self.matches(prior.account, account) {
            generation = prior.generation
        } else {
            if prior != nil {
                await revoke(profile)
                try await requireObserved(profile, credential: credential)
            }
            generation = identities[profile]?.generation ?? UUID()
        }
        identities[profile] = Identity(digest: credential.digest, account: account, generation: generation)
        if recovering, profile.expectedAccount != nil { blocked[profile.id] = nil }
        authFailed.remove(profile)
        return account
    }

    private func read(
        _ key: ReadKey, credential: Credentials, account: ForgeAccount, intent: ForgeIntent, optionalDetail: Bool,
        resource: String, action: UUID, maximumAge: TimeInterval
    ) async throws -> Data {
        var request = key.representation
        let prior = cache[key]
        // Another owner may have finished between the initial miss and registration.
        if let prior, prior.readAt.duration(to: .now) < .seconds(maximumAge) { return prior.body }
        request.setValue(prior?.etag, forHTTPHeaderField: "If-None-Match")
        activeReadProfiles[action] = key.profile.id
        defer { activeReadProfiles[action] = nil }
        let response = try await send(
            request, profile: key.profile, credential: credential, account: account, intent: intent,
            resource: resource, action: action, generation: key.generation, optionalDetail: optionalDetail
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

    private func send(
        _ prepared: URLRequest, profile: SourceControlProfile, credential: Credentials, account: ForgeAccount?,
        intent: ForgeIntent, resource: String, action: UUID, identity: Bool = false, generation: UUID? = nil, optionalDetail: Bool = false,
        mutation: Bool = false
    ) async throws -> ForgeHTTPResponse {
        let response = try await self.budgeted(
            profile, account: account.map { String($0.id) }, resource: resource, intent: intent, action: action,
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
    private func budgeted<Value: Sendable>(
        _ profile: SourceControlProfile, account: String?, resource: String, intent: ForgeIntent,
        action: UUID, countsHTTP: Bool = true, optionalDetail: Bool = false,
        quotaResource: ForgeQuotaResource? = nil, bootstrapAccount: String? = nil,
        operation: @escaping @Sendable () async throws -> ForgeBudgetResult<Value>
    ) async throws -> Value {
        do {
            return try await budget.perform(
                host: profile.host, account: account, resource: resource, automatic: intent == .automatic,
                optional: optionalDetail, action: action, countsHTTP: countsHTTP,
                quotaResource: quotaResource, bootstrapAccount: bootstrapAccount, operation: operation
            )
        } catch ForgeBudgetError.paused(let reason, let until) {
            throw ForgeError.paused(reason, until: until)
        }
    }

    private static func representationResource(_ request: URLRequest) -> String {
        let method = request.httpMethod ?? ""
        let destination = request.url?.absoluteString ?? ""
        var digest = SHA256()
        digest.update(data: Data("\(method) \(destination)\n".utf8))
        if let body = request.httpBody { digest.update(data: body) }
        return digest.finalize().description
    }

    private static func successBody(_ response: ForgeHTTPResponse) throws -> Data {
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

    private func requireCurrent(_ profile: SourceControlProfile) async throws {
        try Task.checkCancellation()
        guard await profileIsCurrent(profile) else {
            identities.removeValue(forKey: profile)
            observedCredentials.removeValue(forKey: profile)
            for key in Array(cache.keys) where key.profile == profile { remove(key) }
            throw ForgeError.profileChanged
        }
    }

    private func requireObserved(_ profile: SourceControlProfile, credential: Credentials) async throws {
        try await requireCurrent(profile)
        guard observedCredentials[profile] == credential.digest else { throw ForgeError.profileChanged }
    }

    @discardableResult
    private func requireIdentity(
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

    private func revoke(_ profile: SourceControlProfile, mismatched: Bool = false) async {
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

    private static func matches(_ lhs: ForgeAccount, _ rhs: ForgeAccount) -> Bool {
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

    private func remove(_ key: ReadKey) {
        if let saved = cache.removeValue(forKey: key) { cachedBytes -= saved.body.count }
    }
}

enum ForgeMutationDispatchError: Error, Sendable {
    case verificationFailed
    case identityLostAfterDispatch
    case ambiguousThrottle
}
