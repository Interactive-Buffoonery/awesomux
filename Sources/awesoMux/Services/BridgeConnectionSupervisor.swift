import AwesoMuxBridgeProtocol
import AwesoMuxCore
import Foundation

/// Validates handshakes for one attach generation and routes frames and
/// connection loss separately for the legacy and browser lanes. Replacing a
/// legacy connection must also default-deny its pending permissions.
///
/// Actor isolation protects the frame consumer's task handle. The connection
/// actor still owns promotion, writes and close.
actor BridgeConnectionSupervisor {
    /// The sequential frame loop also processes replacement handshakes.
    /// Return promptly instead of awaiting a user's decision here: the new
    /// helper's 5 s `BridgeTunables.helloDeadline` keeps ticking.
    typealias FrameSink = @Sendable (BridgeEnvelope, BridgeConnectionActor.Generation) async -> Void
    /// See `FrameSink`'s doc comment — the same promptness contract applies.
    typealias ConnectionLostSink = @Sendable (BridgeConnectionActor.ConnectionID) async -> Void
    typealias BrowserRequestSink = @Sendable (BridgeEnvelope, BridgeConnectionActor.Generation) async -> Void
    typealias BrowserConnectionLostSink = @Sendable (BridgeConnectionActor.Generation) async -> Void

    /// Protocol strings this app build accepts in `hello.proto`. Mirrors
    /// `BridgeHelperCommand.supportedProtocols` on the helper side — declared
    /// independently because the app and the helper are different targets
    /// with no shared dependency between them; the wire is the contract, not
    /// shared Swift code, so the two lists must be kept in sync by hand.
    static let supportedProtocols = ["awesomux-bridge-v1", "awesomux-browser-v1"]

    private let connectionActor: BridgeConnectionActor
    private let expectedToken: String
    private let expectedSession: String
    private let supportedProtocols: [String]
    private let frameSink: FrameSink
    private let connectionLostSink: ConnectionLostSink
    private let browserRequestSink: BrowserRequestSink
    private let browserConnectionLostSink: BrowserConnectionLostSink
    private let wallNow: @Sendable () -> Date
    private var consumeTask: Task<Void, Never>?
    /// The generation of whichever connection is currently active, per the
    /// last successful promotion this handler ran. An `.envelope` delivery
    /// can be sitting in `frames` behind a not-yet-processed `hello` that
    /// replaces its own connection (both frames land on the actor's single
    /// stream from independent dispatch-source callbacks, in whatever order
    /// the actor happened to service them) — by the time this handler's
    /// strictly-sequential loop reaches that envelope, its connection may
    /// already be dead and its `connectionLostSink` already fired. Comparing
    /// against this field is how `handle(_:)` catches that and drops the
    /// stale delivery instead of resurrecting pending state for a connection
    /// that no longer exists.
    private var activeGeneration: BridgeConnectionActor.Generation?
    private var activeBrowserGeneration: BridgeConnectionActor.Generation?

    init(
        connectionActor: BridgeConnectionActor,
        expectedToken: String,
        expectedSession: String,
        supportedProtocols: [String] = BridgeConnectionSupervisor.supportedProtocols,
        wallNow: @escaping @Sendable () -> Date = Date.init,
        frameSink: @escaping FrameSink,
        connectionLostSink: @escaping ConnectionLostSink,
        browserRequestSink: @escaping BrowserRequestSink = { _, _ in },
        browserConnectionLostSink: @escaping BrowserConnectionLostSink = { _ in }
    ) {
        // An empty token/session would make `constantTimeEquals`'s
        // equal-length-empty-arrays case (and a plain `==` on two empty
        // sessions) pass for free — a minting bug that silently degrades
        // the handshake to no real authentication, rather than one that
        // fails loudly. Crashing here trades a quiet auth bypass for a
        // noisy, immediate one, which is the right side of that trade for a
        // per-attach secret that should never legitimately be empty.
        precondition(!expectedToken.isEmpty, "BridgeConnectionSupervisor requires a non-empty token")
        precondition(!expectedSession.isEmpty, "BridgeConnectionSupervisor requires a non-empty session")
        self.connectionActor = connectionActor
        self.expectedToken = expectedToken
        self.expectedSession = expectedSession
        self.supportedProtocols = supportedProtocols
        self.wallNow = wallNow
        self.frameSink = frameSink
        self.connectionLostSink = connectionLostSink
        self.browserRequestSink = browserRequestSink
        self.browserConnectionLostSink = browserConnectionLostSink
    }

    /// Starts the underlying listener and begins draining its frame stream.
    /// Idempotent the same way `BridgeConnectionActor.start()` is — but that
    /// idempotence is exactly why the reservation guard must run *before*
    /// the first `await`: two overlapping `start()` calls are two separate
    /// actor-isolated invocations that can each reach a suspension point and
    /// interleave, so checking `consumeTask == nil` after an `await` would
    /// let both see `nil` and each install their own consuming `Task` — one
    /// silently orphaned, splitting `frames` delivery between two loops
    /// instead of one. Reserving the slot synchronously, before any `await`,
    /// closes that window.
    func start() async {
        guard consumeTask == nil else { return }
        // Captures the stream itself, not `connectionActor` — `frames` is a
        // `nonisolated let`, so hoisting it here means the closure below
        // holds no strong reference to the actor at all. That matters for
        // teardown: this type's own `deinit` cancels the task as a fast
        // path, but cancellation alone doesn't force an `AsyncStream`
        // iteration to stop. What actually guarantees this loop ends is
        // `connectionActor`'s reference count reaching zero once nothing
        // (including this closure) still holds it, which runs its own
        // `deinit` → `frameContinuation.finish()` → this `for await` resumes
        // with `nil`. Capturing `connectionActor` here instead would have
        // kept it alive forever through this very closure — a resource leak
        // (open listener socket, live handshake acceptor with a stale
        // token) for any caller that drops the supervisor without an
        // explicit `shutdown()`.
        let frameStream = connectionActor.frames
        await connectionActor.setConnectionLostHandler { [weak self] connection, generation in
            await self?.handleUnexpectedConnectionLoss(connection, generation: generation)
        }
        await connectionActor.setBrowserConnectionLostHandler { [weak self] generation in
            await self?.handleUnexpectedBrowserConnectionLoss(generation: generation)
        }
        consumeTask = Task { [weak self] in
            for await delivery in frameStream {
                guard let self else { return }
                await self.handle(delivery)
            }
        }
        await connectionActor.start()
    }

    /// Fast-path teardown for a supervisor that is simply dropped without an
    /// explicit `shutdown()` call — mirrors `BridgeConnectionActor.deinit`'s
    /// own belt-and-braces cancellation of everything it owns. The `start()`
    /// doc comment above covers why this alone isn't load-bearing for
    /// correctness (the stream-finishes-on-actor-deinit path is), but there's
    /// no reason to leave a cancellable task unpredictably running longer
    /// than it has to.
    deinit {
        consumeTask?.cancel()
    }

    /// App → helper passthrough so permission-decision callers never touch
    /// `BridgeConnectionActor` directly — they route through the supervisor's
    /// handshake/generation bookkeeping instead.
    func sendPermissionDecision(
        envelope: BridgeEnvelope,
        generation: BridgeConnectionActor.Generation
    ) async -> Bool {
        await connectionActor.send(envelope, generation: generation)
    }

    func sendBrowserResult(
        envelope: BridgeEnvelope,
        generation: BridgeConnectionActor.Generation
    ) async -> Bool {
        guard generation == activeBrowserGeneration else { return false }
        return await connectionActor.send(envelope, generation: generation)
    }

    func isBrowserGenerationActive(_ generation: BridgeConnectionActor.Generation) async -> Bool {
        guard generation == activeBrowserGeneration else { return false }
        return await connectionActor.isActive(generation, lane: .browser)
    }

    /// Awaits the consuming `Task`'s actual end, not just its cancellation
    /// request — `Task.cancel()` doesn't abort an in-flight `await` on
    /// `frameSink`/`connectionLostSink`, so returning right after `cancel()`
    /// would let a sink call keep running (and mutate downstream state)
    /// after a caller believes shutdown is complete. `connectionActor
    /// .shutdown()` finishes `frames`, which is what lets the loop's *next*
    /// iteration exit; the final `await task?.value` is what makes this
    /// method itself a true quiescence boundary.
    func shutdown() async {
        let task = consumeTask
        consumeTask = nil
        task?.cancel()
        await connectionActor.shutdown()
        await task?.value
    }

    // MARK: - Frame handling

    private func handle(_ delivery: BridgeConnectionActor.FrameDelivery) async {
        switch delivery.frame {
        case .handshake(.hello(let proto, let token, let session, _, _)):
            await handleHello(
                proto: proto, token: token, session: session,
                connection: delivery.connection, generation: delivery.generation
            )
        case .handshake:
            // `BridgeConnectionActor.consume(_:)` closes a connection itself
            // on any inbound handshake frame other than `hello` (see
            // "inbound hello ack closes the connection" in
            // BridgeConnectionActorTests) — a `hello-ack`/`hello-nack` sent
            // *to* the app never reaches `frames`. Nothing to do here unless
            // that invariant changes.
            break
        case .envelope(let envelope):
            // The actor only yields `.envelope` frames once a connection is
            // promoted and direction-allowlisted (`activeConnection == id` in
            // its own `consume(_:)`), so every envelope reaching here is
            // already post-handshake — the frame sink never sees a handshake
            // frame. That check was made when the actor read the bytes,
            // though, not when this handler runs — see `activeGeneration`'s
            // doc comment for why a stale one must still be dropped here.
            if delivery.generation == activeGeneration {
                await frameSink(envelope, delivery.generation)
            } else if delivery.generation == activeBrowserGeneration {
                await browserRequestSink(envelope, delivery.generation)
            }
        }
    }

    private func handleUnexpectedBrowserConnectionLoss(
        generation: BridgeConnectionActor.Generation
    ) async {
        guard activeBrowserGeneration == generation else { return }
        activeBrowserGeneration = nil
        await browserConnectionLostSink(generation)
    }

    private func handleUnexpectedConnectionLoss(
        _ connection: BridgeConnectionActor.ConnectionID,
        generation: BridgeConnectionActor.Generation
    ) async {
        guard activeGeneration == generation else { return }
        activeGeneration = nil
        await connectionLostSink(connection)
    }

    /// Check protocol, token, then session, stopping at the first failure.
    /// Only an unsupported protocol gets a `hello-nack`. Authentication and
    /// session mismatches close the connection silently.
    private func handleHello(
        proto: String,
        token: String,
        session: String,
        connection: BridgeConnectionActor.ConnectionID,
        generation: BridgeConnectionActor.Generation
    ) async {
        guard supportedProtocols.contains(proto) else {
            _ = await connectionActor.send(.helloNack(supported: supportedProtocols), generation: generation)
            await connectionActor.close(connection)
            return
        }
        // Use the frame reader's comparison so token checks cannot
        // short-circuit on the first differing byte.
        guard BridgeFrameReader.constantTimeEquals(token, expectedToken) else {
            await connectionActor.close(connection)
            return
        }
        // `session` is a correlation id, not a secret — plain `==` matches
        // how `BridgeFrameReader` validates envelope `session` fields.
        guard session == expectedSession else {
            await connectionActor.close(connection)
            return
        }

        let lane: BridgeConnectionActor.Lane = proto == "awesomux-browser-v1" ? .browser : .legacy
        guard let lanePromotion = await connectionActor.promoteToActive(connection, lane: lane) else {
            // `promoteToActive` already closed `connection` itself (generation
            // counter exhausted, or the connection vanished between the frame
            // landing and this handler running) — nothing left to ack.
            return
        }
        let promotion: BridgeConnectionActor.Promotion
        switch lanePromotion {
        case .busy:
            _ = await connectionActor.send(.helloBusy(proto: proto), generation: generation)
            await connectionActor.close(connection)
            return
        case .promoted(let value):
            promotion = value
        }
        switch lane {
        case .legacy:
            activeGeneration = promotion.generation
            if let replaced = promotion.replacedConnection {
                await connectionLostSink(replaced)
            }
        case .browser:
            activeBrowserGeneration = promotion.generation
        }
        _ = await connectionActor.send(
            .helloAck(session: expectedSession, proto: proto, timestamp: wallNow().timeIntervalSince1970),
            generation: promotion.generation
        )
    }
}
