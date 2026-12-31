import CryptoKit
import Foundation

actor ForgeClient {
    static let shared = ForgeClient()
    nonisolated static let identityDidChange = Notification.Name("ForgeClient.identityDidChange")

    struct RequestContext: Sendable {
        let resource: String
        let intent: ForgeIntent
        let action: UUID
    }

    struct Credentials: Sendable {
        let token: String
        let digest: SHA256.Digest
    }

    struct Identity {
        let digest: SHA256.Digest
        let account: ForgeAccount
        let generation: UUID
    }

    struct ReadKey: Hashable, Sendable {
        let profile: SourceControlProfile
        let digest: SHA256.Digest
        let generation: UUID?
        let representation: URLRequest
        let body: Data?
    }

    struct CachedRead {
        let body: Data
        let etag: String?
        let readAt: ContinuousClock.Instant
        let resource: String
    }

    let budget: ForgeBudget
    let profileIsCurrent: @MainActor @Sendable (SourceControlProfile) -> Bool
    let protocolClasses: [AnyClass]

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
    var observedCredentials: [SourceControlProfile: SHA256.Digest] = [:]
    var identities: [SourceControlProfile: Identity] = [:]
    var blocked: [UUID: SourceControlProfile] = [:]
    var authFailed: Set<SourceControlProfile> = []
    var cache: [ReadKey: CachedRead] = [:]
    var activeReadProfiles: [UUID: UUID] = [:]
    var cachedBytes = 0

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
        let expected = try expectedAccount(profile, request: request, intent: intent, requiredGeneration: requiredCredentialGeneration)
        let canRecover = intent == .explicit && !request.isMutation
        let resource = request.resourceKey ?? Self.representationResource(prepared)
        let context = RequestContext(resource: resource, intent: intent, action: action)
        let (credential, account) = try await verifyAccount(profile, context: context, mutation: request.isMutation, canRecover: canRecover)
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
                prepared, profile: profile, credential: credential, account: account, context: context, generation: generation,
                mutation: true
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
                prepared, profile: profile, credential: credential, account: account, context: context, generation: generation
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
                key, credential: credential, account: account, context: context,
                policy: .init(optionalDetail: request.optionalDetail, maximumAge: maximumAge))
        }
        try await requireIdentity(profile, credential: credential, generation: generation)
        return (data, generation)
    }

    private func expectedAccount(_ profile: SourceControlProfile, request: ForgeRequest, intent: ForgeIntent, requiredGeneration: UUID?)
        throws -> ForgeAccount
    {
        guard intent != .automatic || (profile.automatic && !request.isMutation) else {
            throw ForgeError.automaticDisabled
        }
        guard !request.isMutation || requiredGeneration != nil else { throw ForgeError.invalidRequest }
        let canRecover = intent == .explicit && !request.isMutation
        guard canRecover || blocked[profile.id] != profile else { throw ForgeError.accountMismatch }
        guard intent != .automatic || !authFailed.contains(profile) else { throw ForgeError.authenticationRequired }
        guard let expected = profile.expectedAccount else { throw ForgeError.authenticationRequired }
        return expected
    }
    private func verifyAccount(_ profile: SourceControlProfile, context: RequestContext, mutation: Bool, canRecover: Bool) async throws -> (
        Credentials, ForgeAccount
    ) {
        let intent = context.intent
        let action = context.action
        let resource = context.resource
        let credential: Credentials
        let account: ForgeAccount
        do {
            credential = try await self.credential(for: profile, intent: intent, action: action)
            account = try await validate(
                profile, credential: credential, intent: intent, action: action, force: mutation,
                resource: mutation ? "identity:" + resource : "identity", canRecover: canRecover
            )
            return (credential, account)
        } catch  where mutation {
            // Failure of the CLI or the separate account lookup cannot be a lost write.
            switch error {
            case ForgeError.authenticationRequired, ForgeError.accountMismatch, ForgeError.profileChanged, ForgeError.paused:
                throw error
            default:
                throw ForgeMutationDispatchError.verificationFailed
            }
        }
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
    func credential(for profile: SourceControlProfile, intent: ForgeIntent, action: UUID) async throws -> Credentials {
        do {
            let credential = try await credentialReads.perform(profile, intent: intent) {
                try await self.budgeted(
                    profile, account: profile.expectedAccount.map { String($0.id) },
                    context: .init(resource: "credential", intent: intent, action: action),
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
                request, profile: profile, credential: credential, account: knownAccount,
                context: .init(resource: resource, intent: intent, action: action), identity: true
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

}
enum ForgeMutationDispatchError: Error, Sendable {
    case verificationFailed
    case identityLostAfterDispatch
    case ambiguousThrottle
}
