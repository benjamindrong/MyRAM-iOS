import Foundation
import CryptoKit
@preconcurrency import MultipeerConnectivity
import NearbySyncCore
import OSLog

// Keeps trusted-peer auto-reconnect idempotent while Multipeer is still negotiating.
struct TrustedPeerReconnectTracker {
    struct Attempt: Equatable {
        let peerID: String
        let incarnation: MCPeerID?
        fileprivate let token: UUID
    }

    private var connectingAttemptsByPeerID: [String: Attempt] = [:]

    var isEmpty: Bool { connectingAttemptsByPeerID.isEmpty }

    mutating func beginConnecting(to peerID: String, incarnation: MCPeerID? = nil) -> Attempt? {
        // Discovery of a replacement does not retire an outstanding invitation.
        // The retained session must finish that attempt before another can begin.
        guard connectingAttemptsByPeerID[peerID] == nil else { return nil }

        let attempt = Attempt(peerID: peerID, incarnation: incarnation, token: UUID())
        connectingAttemptsByPeerID[peerID] = attempt
        return attempt
    }

    mutating func finishConnecting(to peerID: String, incarnation: MCPeerID? = nil) {
        if let incarnation, connectingAttemptsByPeerID[peerID]?.incarnation != incarnation { return }
        connectingAttemptsByPeerID.removeValue(forKey: peerID)
    }

    @discardableResult
    mutating func finishConnecting(_ attempt: Attempt) -> Bool {
        guard connectingAttemptsByPeerID[attempt.peerID] == attempt else { return false }

        finishConnecting(to: attempt.peerID)
        return true
    }

    func connectingAttempt(to peerID: String) -> Attempt? {
        connectingAttemptsByPeerID[peerID]
    }

    func isConnecting(to peerID: String) -> Bool {
        connectingAttemptsByPeerID[peerID] != nil
    }
}

protocol MyRAMSyncTransporting: AnyObject {
    func invite(
        _ peerID: MCPeerID,
        context: Data,
        timeout: TimeInterval
    )
    func connectedPeers() async -> [MCPeerID]
    func hasConnectedPeer(_ peerID: MCPeerID) -> Bool
    /// The session's connected peers now, for synchronous exclusivity decisions.
    var currentConnectedPeers: [MCPeerID] { get }
    func send(_ data: Data, toPeers peers: [MCPeerID], mode: MCSessionSendDataMode) async throws
}

// Runs potentially blocking Multipeer operations away from SwiftUI's main actor.
private final class MyRAMMultipeerTransport: MyRAMSyncTransporting {
    private let browser: MCNearbyServiceBrowser
    private let session: MCSession
    private let queue = DispatchQueue(label: "com.myram.nearby-sync.transport")

    private let diagnostics: MyRAMSyncTransportDiagnostics

    init(browser: MCNearbyServiceBrowser, session: MCSession, diagnostics: MyRAMSyncTransportDiagnostics) {
        self.browser = browser
        self.session = session
        self.diagnostics = diagnostics
    }

    func invite(
        _ peerID: MCPeerID,
        context: Data,
        timeout: TimeInterval
    ) {
        queue.async { [browser, session, diagnostics] in
            diagnostics.record("invitation.dispatched", session: session, peer: peerID, owner: browser, context: context)
            browser.invitePeer(
                peerID,
                to: session,
                withContext: context,
                timeout: timeout
            )
            diagnostics.record("invitation.returned", session: session, peer: peerID, owner: browser, context: context)
        }
    }

    func connectedPeers() async -> [MCPeerID] {
        await withCheckedContinuation { continuation in
            queue.async { [session] in
                continuation.resume(returning: session.connectedPeers)
            }
        }
    }

    func hasConnectedPeer(_ peerID: MCPeerID) -> Bool {
        session.connectedPeers.contains(peerID)
    }

    var currentConnectedPeers: [MCPeerID] { session.connectedPeers }

    func send(_ data: Data, toPeers peers: [MCPeerID], mode: MCSessionSendDataMode) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [session] in
                do {
                    try session.send(data, toPeers: peers, with: mode)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

@MainActor
protocol MyRAMSyncControlling: AnyObject {
    var applicationSyncEnabled: Bool { get }
    var onChangesReceived: (([SyncChange]) async -> [LegacyIncomingChangeResult])? { get set }
    var onLocalChangesAcknowledged: (([SyncChange]) async -> Void)? { get set }
    var onBatchReceived: ((SyncBatch) async -> SyncConvergenceRemoteBatchDisposition)? { get set }
    /// Durably persists an incoming batch before convergence processing. A true
    /// result is necessary but not sufficient for transport acknowledgement; the
    /// convergence disposition must also permit acknowledgement.
    var onDurablyCaptureIncomingBatch: ((SyncBatch) async -> Bool)? { get set }

    func recordLocalChange(
        entityType: SyncEntityType,
        entityID: String,
        operation: SyncOperation,
        payload: Data,
        updatedAt: Date
    )

    func publishConflictResolutionChecked(_ payload: MyRAMSyncConflictPayload) async throws

    func acceptLocalBatch(_ batch: SyncBatch) async throws
}

enum LegacyIncomingCandidateDisposition: Equatable, Sendable {
    case applied
    case retryRequired
    case quarantined
}

struct LegacyIncomingChangeResult: Equatable, Sendable {
    let changeID: UUID
    let disposition: LegacyIncomingCandidateDisposition
}

enum CheckedConflictPublicationError: Error, Equatable {
    case recoveryInProgress
    case queueAdmissionNotDurable
    case queueAdmissionSuperseded
}

@MainActor
protocol MyRAMSyncConvergenceStatusConfiguring: AnyObject {
    var pinnedTextOutboundOwner: MacLegacyOutboundOwner? { get set }
    var pinnedTextOutboundReady: (() -> Bool)? { get set }
    var onPinnedTextTransferReceived: ((SyncConvergencePinnedTextTransferDelivery, Bool) async throws -> SyncConvergencePinnedTextTransferAcknowledgement?)? { get set }
    var onFlushLocalConvergenceRequested: (() async -> Void)? { get set }
    var localConvergencePendingCountProvider: (() -> Int)? { get set }
    var durableIncomingBatchesProvider: (() -> [SyncBatch])? { get set }
    var incomingConvergenceStatusProvider: (() -> String)? { get set }
    func registerRetainedIncomingAcknowledgementRoutes()

    func refreshPendingSyncStatus() async
}

@MainActor
protocol MyRAMSyncBootstrapConfiguring: AnyObject {
    var onPrepareLocalOwnershipForBootstrap:
        (() async -> SyncBootstrapLocalOwnershipPreparationResult)? { get set }
    var localBootstrapOwnershipSnapshotProvider: (() -> FileBackedSyncBatchQueueSnapshot)? { get set }
    var removeLocalBootstrapOwnership: ((Set<SyncBatchID>) throws -> Void)? { get set }
    var buildProtectedBootstrapSnapshot: (() throws -> SyncPeerBootstrapSnapshot)? { get set }
    var buildBootstrapSnapshot: (() throws -> SyncPeerBootstrapSnapshot)? { get set }
    var applyBootstrapSnapshot: ((SyncPeerBootstrapSnapshot) throws -> SyncPeerBootstrapApplyDisposition)? { get set }
    var onBootstrapPresentationRefresh: (() -> Void)? { get set }
    var onResumeIncomingAfterBootstrap: (() async -> Void)? { get set }
    var bootstrapConflictLifecycleForReadOnlyDiagnostics:
        ((UUID) throws -> SyncBootstrapStructuralConflictLifecycle?)? { get set }

    func resumeBootstrapAfterConflictResolution() async
}

@MainActor
protocol PendingSyncQueueAdministrating: AnyObject {
    func suspendOutboundForRecovery()
    func resumeOutboundAfterRecovery()

    func legacyQueueSnapshot() async -> SyncQueueSnapshot
    func legacyQueueHealth() async -> SyncQueuePersistenceHealth
    func replaceLegacyQueueSnapshot(_ snapshot: SyncQueueSnapshot) async throws

    func unsentBatchQueueSnapshot() -> FileBackedSyncBatchQueueSnapshot
    func replaceUnsentBatches(_ batches: [SyncBatch]) async throws

    func refreshPendingSyncStatus() async
    func flushAllOutboundWork()
}

extension MyRAMSyncControlling {
    var applicationSyncEnabled: Bool { true }
    func publishConflictResolutionChecked(_ payload: MyRAMSyncConflictPayload) async throws {
        throw CheckedConflictPublicationError.queueAdmissionNotDurable
    }

    func recordLocalChange(
        entityType: SyncEntityType,
        entityID: String,
        payload: Data,
        updatedAt: Date
    ) {
        recordLocalChange(
            entityType: entityType,
            entityID: entityID,
            operation: .upsert,
            payload: payload,
            updatedAt: updatedAt
        )
    }
}

@MainActor
final class MyRAMSyncController: NSObject, ObservableObject {
    private static let transportLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.northsignalstudio.myram",
        category: "SyncBatchTransport"
    )

    private struct TargetMutationTail {
        let operationID: UUID
        let task: Task<Void, Never>
    }

    private struct IncomingBatchWork {
        let batch: SyncBatch
        let peerID: MCPeerID
    }

    private struct PendingReceivedBootstrap {
        let snapshot: SyncPeerBootstrapSnapshot
        let peerID: MCPeerID
        let coveredNoteIDs: Set<SyncBatchNoteID>
    }

    private enum InvitationOrigin {
        case manual
        case discovery
        case retry
    }

    private struct ReconnectEpoch {
        let incarnation: MCPeerID
        var attempts: Int
        var awaitingTerminalCallback: Bool
    }

    @Published private(set) var availablePeers: [MyRAMDiscoveredPeer] = []
    @Published private(set) var connectedPeers: [String] = []
    @Published private(set) var pendingChangeCount = 0
    @Published private(set) var pendingSyncStatus = PendingSyncStatus.empty
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var lastConnectionEvent = "Networking has not started"

    let localPeerName: String
    var onChangesReceived: (([SyncChange]) async -> [LegacyIncomingChangeResult])?
    var onLocalChangesAcknowledged: (([SyncChange]) async -> Void)?
    var onBatchReceived: ((SyncBatch) async -> SyncConvergenceRemoteBatchDisposition)?
    var onPinnedTextTransferReceived: ((SyncConvergencePinnedTextTransferDelivery, Bool) async throws -> SyncConvergencePinnedTextTransferAcknowledgement?)?
    var pinnedTextOutboundOwner: MacLegacyOutboundOwner?
    var pinnedTextOutboundReady: (() -> Bool)?
    var onDurablyCaptureIncomingBatch: ((SyncBatch) async -> Bool)?
    var onFlushLocalConvergenceRequested: (() async -> Void)?
    var localConvergencePendingCountProvider: (() -> Int)?
    var durableIncomingBatchesProvider: (() -> [SyncBatch])?
    var incomingConvergenceStatusProvider: (() -> String)?
    var onPrepareLocalOwnershipForBootstrap:
        (() async -> SyncBootstrapLocalOwnershipPreparationResult)?
    var localBootstrapOwnershipSnapshotProvider: (() -> FileBackedSyncBatchQueueSnapshot)?
    var removeLocalBootstrapOwnership: ((Set<SyncBatchID>) throws -> Void)?
    var buildProtectedBootstrapSnapshot: (() throws -> SyncPeerBootstrapSnapshot)?
    var buildBootstrapSnapshot: (() throws -> SyncPeerBootstrapSnapshot)?
    var applyBootstrapSnapshot: ((SyncPeerBootstrapSnapshot) throws -> SyncPeerBootstrapApplyDisposition)?
    var onBootstrapPresentationRefresh: (() -> Void)?
    var onResumeIncomingAfterBootstrap: (() async -> Void)?
    var bootstrapConflictLifecycleForReadOnlyDiagnostics:
        ((UUID) throws -> SyncBootstrapStructuralConflictLifecycle?)?
#if DEBUG
    var onOrdinaryTargetMutationReadyForTesting: (() async -> Void)?
    var onCheckedPublicationLeaseAcquiredForTesting: (() async -> Void)?
    var onBootstrapOwnershipPreflightCompletedForTesting: (() async -> Void)?
    var onBootstrapCandidateCapturedForTesting: (() async -> Void)?
#endif

    private let runtimeConfiguration: MyRAMSyncRuntimeConfiguration
    nonisolated private let transportDiagnostics: MyRAMSyncTransportDiagnostics
    nonisolated private let connectionLedger: SyncPeerConnectionLedger
    var applicationSyncEnabled: Bool { runtimeConfiguration.applicationSyncEnabled }

    private let serviceType = "myram-sync"
    private let peerID: MCPeerID
    private let trustedPeerStore = UserDefaultsTrustedPeerStore(key: "myram.sync.trustedPeers")
    private let syncStore = InMemorySyncStore()
    private let syncEngine: SyncEngine
    private let session: MCSession
    private let advertiser: MCNearbyServiceAdvertiser
    private let browser: MCNearbyServiceBrowser
    private let transport: MyRAMSyncTransporting
    private var reconnectTracker = TrustedPeerReconnectTracker()
    private var reconnectRetryTasks: [String: Task<Void, Never>] = [:]
    private var reconnectRetryDelayNanoseconds: UInt64 = 1_000_000_000
    private let invitationTimeoutWindow: TimeInterval = 13
    private let maximumAutomaticInvitationsPerEpoch = 3
    private var reconnectEpochByDeviceID: [String: ReconnectEpoch] = [:]
    private var lastInvitationUptimeByDeviceID: [String: TimeInterval] = [:]
    private var invitationRoleByPeerID: [MCPeerID: SyncBatchInvitationRole] = [:]
    private var reconnectClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var reconnectSleeper: (UInt64) async throws -> Void = {
        try await Task.sleep(nanoseconds: $0)
    }
    private var peerCapabilityRegistry: SyncBatchPeerCapabilityRegistry
    private var bootstrapStateByPeerDeviceID: [String: SyncPeerBootstrapPendingState] = [:]
    private var inboundFormattingBaselineCoveredNoteIDsByPeerDeviceID:
        [String: Set<SyncBatchNoteID>] = [:]
    private var inboundProtectedBootstrapNoteIDsByPeerDeviceID: [String: Set<UUID>] = [:]
    private var bootstrapPreparationPeerDeviceIDs: Set<String> = []
    private var bootstrapCapabilityResolutionTasks: [String: Task<Void, Never>] = [:]
    private var bootstrapRetryTasks: [String: Task<Void, Never>] = [:]
    private var bootstrapPreflightRetryAttemptByPeerDeviceID: [String: Int] = [:]
    private let bootstrapPreflightRetryDelayNanoseconds: [UInt64] = [
        250_000_000,
        500_000_000,
        1_000_000_000,
        2_000_000_000
    ]
    private var bootstrapRetryDelayNanoseconds: [UInt64] = [
        250_000_000,
        500_000_000,
        1_000_000_000
    ]
    private lazy var debouncedSender = DebouncedChangeSender { [weak self] in
        await self?.requestLegacyFlush()
    }
    private let unsentBatches: FileBackedSyncBatchQueue
    private var acknowledgementOutbox = SyncBatchAcknowledgementOutbox()
    private var outstandingBatchDeliveries = SyncBatchOutstandingDeliveryTracker()
    private var outstandingPinnedTextTransfers = SyncBatchOutstandingDeliveryTracker()
    private var pinnedTextTransferRetryTask: Task<Void, Never>?
    private var pinnedTextTransferRetryAttempt = 0
    private let pinnedTextTransferRetryDelays: [UInt64] = [250_000_000, 500_000_000, 1_000_000_000, 2_000_000_000]
    private var isFlushingPinnedTextTransfers = false
    private var pinnedTextTransferActivationEnabled: Bool {
        SyncPinnedTextTransferTransportCapability.isEnabled
    }

    private var canUsePinnedTextTransfer: Bool {
        pinnedTextTransferActivationEnabled && pinnedTextOutboundOwner != nil
            && pinnedTextOutboundReady?() == true && onPinnedTextTransferReceived != nil
            && buildProtectedBootstrapSnapshot != nil && applyBootstrapSnapshot != nil
    }
    private var pendingBatchReceives = SyncBatchPendingReceiveTracker()
    private var acknowledgementPeerByRemoteBatchID: [SyncBatchID: String] = [:]
    private var isFlushingLegacy = false
    private var pendingLegacyFlushAfterActiveSend = false
    private var outboundFlushRequestedWhileRecoverySuspended = false
    private var isOutboundSuspendedForRecovery = false
    private var targetMutationTails: [String: TargetMutationTail] = [:]
    private var checkedPublicationLeaseCount = 0
    private var recoveryRequested = false
    private var hasStartedNetworking = false
    private let verificationCandidate: String?
    /// Verification candidates announced on a live connection, by peer device.
    /// Discovery info is not used: it can describe an earlier process of a peer
    /// that kept its MCPeerID. Each value is bound to the connection it arrived
    /// on, so a reconnect of the same MCPeerID can never read the previous
    /// process's value. Disconnect also clears it.
    @Published private var currentSessionVerificationCandidateByPeerDeviceID:
        [String: (peerID: MCPeerID, candidate: String, connection: SyncPeerConnectionLedger.Connection)] = [:]
    private var pendingIncomingBatchWork: [IncomingBatchWork] = []
    private var isProcessingIncomingBatchWork = false
    private var pendingReceivedBootstrapByPeerDeviceID: [String: PendingReceivedBootstrap] = [:]

    init(
        unsentBatchQueueFileURL: URL? = MyRAMSyncController.unsentBatchQueueFileURL(),
        pendingChangesFileURL: URL? = nil,
        startsNetworking: Bool = true,
        configurationBundle: Bundle = .main,
        transport: MyRAMSyncTransporting? = nil
    ) {
        let configuration = MyRAMSyncRuntimeConfiguration.current(bundle: configurationBundle)
        // Only validated Verification identities may bind the isolated MPC service.
        let effectiveServiceType = configuration.verificationServiceType ?? serviceType
        runtimeConfiguration = configuration
        verificationCandidate = configuration.testHostCandidate(bundle: configurationBundle)
        transportDiagnostics = MyRAMSyncTransportDiagnostics(configuration: configuration)
        let deviceName = MyRAMDeviceIdentity.currentDisplayName()
        let storedDeviceID = MyRAMDeviceIdentity.currentDeviceID()
        let peer = MyRAMSyncDeviceIdentityStore.currentPeerID(displayName: "\(deviceName)|\(storedDeviceID)")

        localPeerName = deviceName
        peerID = peer
        syncEngine = SyncEngine(
            deviceID: storedDeviceID,
            store: syncStore,
            queue: SyncQueue(persistence: FileBackedSyncQueuePersistence(
                fileURL: pendingChangesFileURL ?? Self.pendingChangesFileURL()
            ))
        )
        session = MCSession(peer: peer, securityIdentity: nil, encryptionPreference: .required)
        advertiser = MCNearbyServiceAdvertiser(
            peer: peer,
            discoveryInfo: SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(
                for: .iosInitiator
            ),
            serviceType: effectiveServiceType
        )
        browser = MCNearbyServiceBrowser(peer: peer, serviceType: effectiveServiceType)
        unsentBatches = FileBackedSyncBatchQueue(fileURL: unsentBatchQueueFileURL)
        self.transport = transport ?? MyRAMMultipeerTransport(browser: browser, session: session, diagnostics: transportDiagnostics)
        let connectionLedger = SyncPeerConnectionLedger()
        self.connectionLedger = connectionLedger
        peerCapabilityRegistry = SyncBatchPeerCapabilityRegistry(connectionLedger: connectionLedger)

        super.init()
        transportDiagnostics.record("owner.created", session: session, peer: peer, detail: "advertiser=\(ObjectIdentifier(advertiser))", owner: browser)

        session.delegate = self
        advertiser.delegate = self
        browser.delegate = self

        if startsNetworking {
            startNetworkingIfNeeded()
        }
    }

    func startNetworkingIfNeeded() {
        // A captured-data restore may run only inside an isolated Verification app.
        // The test-mode identity itself prevents any MPC advertising or browsing.
        guard !runtimeConfiguration.isOfflineRestoreVerification else { return }
        guard !hasStartedNetworking else { return }
        hasStartedNetworking = true
        lastConnectionEvent = "Browsing for nearby MyRAM devices"
        transportDiagnostics.record("networking.start", session: session)
        advertiser.startAdvertisingPeer()
        browser.startBrowsingForPeers()

        guard applicationSyncEnabled else { return }
        Task {
            await updatePendingCount()
            await requestLegacyFlush()
        }
    }

#if DEBUG
    var retainedSessionForInvitationTests: MCSession { session }

    func configureReconnectSchedulerForTesting(
        clock: @escaping () -> TimeInterval,
        sleeper: @escaping (UInt64) async throws -> Void
    ) {
        reconnectClock = clock
        reconnectSleeper = sleeper
    }
#endif

    deinit {
        transportDiagnostics.record("owner.deinit", session: session)
        reconnectRetryTasks.values.forEach { $0.cancel() }
        bootstrapRetryTasks.values.forEach { $0.cancel() }
        pinnedTextTransferRetryTask?.cancel()
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
        session.disconnect()
    }

    var connectionSummary: String {
        connectedPeers.isEmpty ? "Disconnected" : connectedPeers.joined(separator: ", ")
    }

    var hasConnectedPeers: Bool {
        !session.connectedPeers.isEmpty
    }

    var connectedVerificationPair: String? {
        // Verification is exclusive: exactly one connected peer, which announced
        // its candidate on the connection that is live now.
        let peers = transport.currentConnectedPeers
        guard let verificationCandidate, peers.count == 1, let peer = peers.first,
              let peerID = UUID(uuidString: MyRAMPeerIdentity(peerID: peer).deviceID),
              let announced = currentSessionVerificationCandidateByPeerDeviceID[peerID.uuidString],
              announced.peerID == peer,
              connectionLedger.isCurrent(announced.connection, for: peer) else { return nil }
        return "\(verificationCandidate)|\(announced.candidate)|\(peerID.uuidString)"
    }

    /// No network operations, conflict resolution, queue drains, or writes.
    /// Only the currently retained receiver snapshot and in-memory queue
    /// projections are used; results cannot reconstruct a previous process.
    var readOnlySyncDiagnostics: String {
        var lines = [
            "schema=myram.iphone.sync-diagnostics.v1",
            "networking_started=\(hasStartedNetworking)",
            "available_peer_count=\(availablePeers.count)",
            "session_connected_count=\(session.connectedPeers.count)",
            "published_connected_count=\(connectedPeers.count)",
            "unsent_count=\(unsentBatches.pendingCount)",
            "legacy_pending_count=\(pendingSyncStatus.legacyChanges)",
            // Durable pinned-text journal entries (atomic transfers and marker groups).
            "pinned_text_journal_pending_count=\((try? pinnedTextOutboundOwner?.pendingCount()).flatMap { $0 } ?? -1)",
            "local_convergence_pending_count=\(localConvergencePendingCountProvider?() ?? -1)",
            "pending_incoming_transport_count=\(pendingIncomingBatchWork.count)",
            "processing_incoming=\(isProcessingIncomingBatchWork)",
            "queue_health_issue_count=\(pendingSyncStatus.healthIssues.count)"
        ]
        let durableIncoming = durableIncomingBatchesProvider?() ?? []
        lines.append("pending_incoming_durable_count=\(durableIncoming.count)")
        lines.append("pending_incoming_durable_hashes=" + durableIncoming.map {
            Self.diagnosticHash($0.id.uuidString)
        }.sorted().joined(separator: ","))
        lines.append("incoming_convergence=" + (incomingConvergenceStatusProvider?() ?? "unavailable"))
        let connectedIDs = Set(session.connectedPeers.map {
            MyRAMPeerIdentity(peerID: $0).deviceID
        })
        lines.append(
            "session_peer_hashes=" +
            connectedIDs.map(Self.diagnosticHash).sorted().joined(separator: ",")
        )
        // A timed-out invitation without a matching terminal MCSession callback
        // remains owned by the framework. It is diagnostic-only, not retryable.
        let indeterminate = availablePeers.filter { peer in
            reconnectTracker.connectingAttempt(to: peer.deviceID)?.incarnation == peer.peerID
                && lastInvitationUptimeByDeviceID[peer.deviceID].map {
                    reconnectClock() - $0 >= invitationTimeoutWindow
                } == true
        }
        lines.append("invitation_indeterminate_count=\(indeterminate.count)")
        lines.append(
            "invitation_indeterminate_peer_hashes=" +
            indeterminate.map { Self.diagnosticHash($0.deviceID) }.sorted().joined(separator: ",")
        )
        for (index, batch) in unsentBatches.pendingBatches.enumerated() {
            lines.append(
                "unsent[\(index)]=batch:\(Self.diagnosticHash(batch.id.uuidString))," +
                "origin:\(Self.diagnosticHash(batch.originDeviceID.uuidString))," +
                "changes:\(batch.changes.count)"
            )
        }
        let ackOwners = acknowledgementOutbox.pendingOwnersForDiagnostics
            .map { "batch:\(Self.diagnosticHash($0.batchID.uuidString))," +
                   "peer:\(Self.diagnosticHash($0.peerDeviceID))" }
            .sorted()
        lines.append("ack_outbox_count=\(ackOwners.count)")
        lines += ackOwners.enumerated().map { "ack_outbox[\($0.offset)]=\($0.element)" }
        let deliveries = outstandingBatchDeliveries.pendingOwnersForDiagnostics
            .map { "batch:\(Self.diagnosticHash($0.batchID.uuidString))," +
                   "peer:\(Self.diagnosticHash($0.peerDeviceID))" }
            .sorted()
        lines.append("awaiting_delivery_ack_count=\(deliveries.count)")
        lines += deliveries.enumerated().map { "delivery[\($0.offset)]=\($0.element)" }
        let receiving = pendingBatchReceives.pendingBatchIDsForDiagnostics
            .map { Self.diagnosticHash($0.uuidString) }.sorted()
        lines.append("receiving_batch_count=\(receiving.count)")
        lines.append("receiving_batch_hashes=\(receiving.joined(separator: ","))")
        lines.append("receiver_pending_bootstrap_peer_count=\(pendingReceivedBootstrapByPeerDeviceID.count)")
        for (index, entry) in pendingReceivedBootstrapByPeerDeviceID.sorted(by: {
            $0.key < $1.key
        }).enumerated() {
            let noteIDs = Set(entry.value.snapshot.notes.map(\.id))
            let missing = noteIDs.subtracting(entry.value.coveredNoteIDs)
            let missingHashes = missing.map { Self.diagnosticHash($0.uuidString) }
                .sorted().joined(separator: ",")
            lines.append(
                "receiver[\(index)]=peer:\(Self.diagnosticHash(entry.key))," +
                "snapshot:\(Self.diagnosticHash(entry.value.snapshot.id.uuidString))," +
                "expected_notes:\(noteIDs.count)," +
                "covered_notes:\(entry.value.coveredNoteIDs.count)," +
                "missing_notes:\(missing.count)," +
                "missing_note_hashes:\(missingHashes)"
            )
            for (noteIndex, noteID) in missing.sorted(by: {
                $0.uuidString < $1.uuidString
            }).enumerated() {
                let state: String
                if let reader = bootstrapConflictLifecycleForReadOnlyDiagnostics {
                    do {
                        state = try reader(noteID)?.rawValue ?? "no_structural_record"
                    } catch {
                        state = "structural_record_read_error"
                    }
                } else {
                    state = "structural_record_unavailable"
                }
                lines.append(
                    "receiver[\(index)]_missing[\(noteIndex)]=note:" +
                    Self.diagnosticHash(noteID.uuidString) +
                    ",structural_conflict_lifecycle:\(state)"
                )
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func diagnosticHash(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(("myram.mac.sync-diagnostics.v1:" + raw).utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

#if DEBUG
    func connectedPeerDeviceIDsForBenchmark() -> [String] {
        session.connectedPeers.map { MyRAMPeerIdentity(peerID: $0).deviceID }
    }
#endif

    var currentDeviceID: String {
        syncEngine.deviceID
    }

    var advertisedBatchSchemaDiscoveryInfo: [String: String] {
        SyncBatchPeerCapabilityCodec.productionDiscoveryInfo
    }

    func effectivePeerCapability(
        forPeerDeviceID peerDeviceID: String
    ) -> SyncBatchPeerCapability {
        peerCapabilityRegistry.effectiveCapability(
            forPeerDeviceID: peerDeviceID
        )
    }

    func hasExplicitPeerV2Support(
        forPeerDeviceID peerDeviceID: String
    ) -> Bool {
        peerCapabilityRegistry.hasExplicitCurrentSessionV2Support(
            forPeerDeviceID: peerDeviceID
        )
    }

    /// Delivers `announcement` on the device's live connection, first
    /// connecting the transport's peer for that device when the test has not.
    func announceCapabilitiesForTesting(
        _ announcement: SyncPeerBootstrapCapabilityAnnouncement,
        forPeerDeviceID peerDeviceID: String
    ) {
        peerCapabilityRegistry.recordCurrentConnectionAnnouncement(
            announcement, forPeerDeviceID: peerDeviceID,
            connection: liveConnectionForTesting(peerDeviceID: peerDeviceID))
    }

    /// "1" announces bootstrap v1 (keeping any other announced field; v1 batches
    /// only otherwise). Any other value is a new connection of the device that
    /// never announced before the fallback deadline.
    func recordBootstrapCapabilityForTesting(
        _ value: String?,
        forPeerDeviceID peerDeviceID: String
    ) {
        guard value == SyncBatchPeerCapabilityCodec.bootstrapDiscoveryInfoValue else {
            connectionLedger.recordState(.connected, for: peerForTesting(peerDeviceID: peerDeviceID))
            peerCapabilityRegistry.recordBootstrapSessionFallbackUnsupported(forPeerDeviceID: peerDeviceID)
            return
        }
        let current = peerCapabilityRegistry.currentConnectionAnnouncement(forPeerDeviceID: peerDeviceID)
        announceCapabilitiesForTesting(current ?? SyncPeerBootstrapCapabilityAnnouncement(
            structuralMarkSchemaVersion: nil, pinnedTextTransferSchemaVersion: nil, batchSchemas: "1"),
            forPeerDeviceID: peerDeviceID)
    }

    /// Announces the structural-mark schema `value` names, keeping any other
    /// announced field (v1 batches only otherwise).
    func recordStructuralMarkCapabilityForTesting(
        _ value: String?,
        forPeerDeviceID peerDeviceID: String
    ) {
        let current = peerCapabilityRegistry.currentConnectionAnnouncement(forPeerDeviceID: peerDeviceID)
        announceCapabilitiesForTesting(SyncPeerBootstrapCapabilityAnnouncement(
            structuralMarkSchemaVersion: value == SyncBatchPeerCapabilityCodec.structuralMarkDiscoveryInfoValue
                ? SyncStructuralMarkTransportSchemaVersion.v1.rawValue : nil,
            pinnedTextTransferSchemaVersion: current?.pinnedTextTransferSchemaVersion,
            batchSchemas: current?.batchSchemas ?? "1",
            verificationCandidate: current?.verificationCandidate),
            forPeerDeviceID: peerDeviceID)
    }

    private func peerForTesting(peerDeviceID: String) -> MCPeerID {
        transport.currentConnectedPeers.first { MyRAMPeerIdentity(peerID: $0).deviceID == peerDeviceID }
            ?? MCPeerID(displayName: "Test|\(peerDeviceID)")
    }

    private func liveConnectionForTesting(peerDeviceID: String) -> SyncPeerConnectionLedger.Connection {
        if let connection = connectionLedger.connection(forPeerDeviceID: peerDeviceID) { return connection }
        connectionLedger.recordState(.connected, for: peerForTesting(peerDeviceID: peerDeviceID))
        guard let connection = connectionLedger.connection(forPeerDeviceID: peerDeviceID) else {
            preconditionFailure("A recorded connection is the device's live connection.")
        }
        return connection
    }

    func beginBootstrapForTesting(to peerID: MCPeerID) async {
        await beginBootstrap(to: peerID)
    }

    func handleBootstrapAcknowledgementForTesting(
        _ acknowledgement: SyncPeerBootstrapAcknowledgement,
        from peerID: MCPeerID,
        protectedWire: Bool = false
    ) async {
        await handleBootstrapAcknowledgement(acknowledgement, from: peerID, protectedWire: protectedWire)
    }

    func inboundFormattingBaselineForTesting(
        peerDeviceID: String
    ) -> Set<SyncBatchNoteID> {
        inboundFormattingBaselineCoveredNoteIDsByPeerDeviceID[
            peerDeviceID
        ] ?? []
    }

    func outboundFormattingBaselineForTesting(
        peerDeviceID: String
    ) -> Set<SyncBatchNoteID> {
        bootstrapStateByPeerDeviceID[peerDeviceID]?
            .outboundAcknowledgedFormattingNoteIDs ?? []
    }

    func handleBatchAcknowledgementForTesting(
        _ acknowledgement: SyncBatchAcknowledgement,
        from peerID: MCPeerID
    ) async {
        await handleBatchAcknowledgement(acknowledgement, from: peerID)
    }

    func isOrdinarySyncReadyForTesting(peerDeviceID: String) -> Bool {
        bootstrapStateByPeerDeviceID[peerDeviceID]?.ordinarySyncReady == true
    }

    func clearBootstrapStateForTesting(peerDeviceID: String) {
        bootstrapStateByPeerDeviceID.removeValue(forKey: peerDeviceID)
    }

    func receiveBootstrapSnapshotForTesting(
        _ snapshot: SyncPeerBootstrapSnapshot,
        from peerID: MCPeerID
    ) async {
        await receiveBootstrapSnapshot(snapshot, from: peerID)
    }

    /// The transport records the disconnect before the controller handles it.
    func handlePeerDisconnectForTesting(peerDeviceID: String) {
        if let peerID = connectionLedger.peerID(forPeerDeviceID: peerDeviceID) {
            connectionLedger.recordState(.notConnected, for: peerID)
        }
        handlePeerDisconnect(peerDeviceID: peerDeviceID)
    }

    func isBootstrapCapabilityResolvedForTesting(peerDeviceID: String) -> Bool {
        peerCapabilityRegistry.isBootstrapCapabilityResolved(forPeerDeviceID: peerDeviceID)
    }

    /// `currentSession` delivers the announcement on the peer's live connection,
    /// first recording that connection when the test has not.
    func handleBootstrapCapabilityAnnouncementForTesting(
        from peerID: MCPeerID,
        announcement: SyncPeerBootstrapCapabilityAnnouncement = .init(),
        currentSession: Bool = false
    ) async {
        if currentSession, connectionLedger.connection(for: peerID) == nil {
            connectionLedger.recordState(.connected, for: peerID)
        }
        await handleBootstrapCapabilityAnnouncement(announcement, from: peerID,
            connection: currentSession ? connectionLedger.connection(for: peerID) : nil)
    }

    func hasCurrentSessionPinnedTextTransferSupportForTesting(peer peerID: MCPeerID) -> Bool {
        peerCapabilityRegistry.hasCurrentSessionPinnedTextTransferSupport(
            forPeerDeviceID: MyRAMPeerIdentity(peerID: peerID).deviceID)
    }

    func recordPeerConnectionStateForTesting(_ state: MCSessionState, for peerID: MCPeerID) {
        connectionLedger.recordState(state, for: peerID)
    }

    func peerConnectionForTesting(_ peerID: MCPeerID) -> SyncPeerConnectionLedger.Connection? {
        connectionLedger.connection(for: peerID)
    }

    func handleBootstrapCapabilityAnnouncementForTesting(
        from peerID: MCPeerID,
        announcement: SyncPeerBootstrapCapabilityAnnouncement,
        receivedOn connection: SyncPeerConnectionLedger.Connection?
    ) async {
        await handleBootstrapCapabilityAnnouncement(announcement, from: peerID, connection: connection)
    }

#if DEBUG
    /// Announces the production batch, bootstrap and structural capabilities
    /// on the live connection, without pinned text.
    func announceProductionCapabilitiesWithoutPinnedTextForTesting(deviceID: String) {
        announceCapabilitiesForTesting(.init(pinnedTextTransferSchemaVersion: nil), forPeerDeviceID: deviceID)
    }

    func flushPinnedTextTransfersForTesting() async {
        await flushPinnedTextTransfers()
    }

    func receivePinnedTextTransferAcknowledgementForTesting(_ acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement,
                                                             from peerID: MCPeerID) async {
        await receivePinnedTextTransferAcknowledgement(acknowledgement, from: peerID)
    }

    func flushOrdinaryLegacyForTesting() async {
        await requestLegacyFlush()
    }

#endif

    func resolveBootstrapCapabilityFallbackForTesting(peerID: MCPeerID) async {
        await resolveBootstrapCapabilityFallback(for: peerID)
    }

    func setBootstrapRetryDelayNanosecondsForTesting(_ values: [UInt64]) {
        bootstrapRetryDelayNanoseconds = values
    }

    func invite(_ peer: MyRAMDiscoveredPeer) {
        invite(peer, origin: .manual)
    }

    private func invite(_ peer: MyRAMDiscoveredPeer, origin: InvitationOrigin) {
        // A captured Pair action or retry must still own the current discovery
        // incarnation before it can touch any reconnect or retry state.
        guard peer.deviceID == MyRAMPeerIdentity(peerID: peer.peerID).deviceID,
              availablePeers.contains(where: {
                  $0.deviceID == peer.deviceID && $0.peerID == peer.peerID
              }) else {
            transportDiagnostics.record("invitation.staleDiscovery.suppressed", session: session, peer: peer.peerID)
            return
        }
        recordReconnectState("invitation.pending.beforeAdmission", peer: peer.peerID)
        guard !transport.hasConnectedPeer(peer.peerID) else {
            cancelReconnectRetry(for: peer.deviceID)
            lastConnectionEvent = "Connected: \(peer.displayName)"
            return
        }
        // An MPC invitation has no supported cancellation API. Do not infer
        // terminality from its timeout, a rediscovery, or a second button tap.
        guard !reconnectTracker.isConnecting(to: peer.deviceID) else {
            recordReconnectState("invitation.pending.suppressed", peer: peer.peerID)
            return
        }
        let prior = reconnectEpochByDeviceID[peer.deviceID]
        switch origin {
        case .manual:
            guard prior?.awaitingTerminalCallback != true else { return }
        case .discovery:
            // Repeated discovery is not a new retry epoch. A failed invitation
            // may resume only after its exact terminal session callback, using
            // the remaining finite budget and the normal retry backoff.
            if let prior, prior.incarnation == peer.peerID {
                if !prior.awaitingTerminalCallback {
                    scheduleReconnect(to: peer)
                }
                return
            }
            guard prior?.awaitingTerminalCallback != true else { return }
        case .retry:
            guard peer.isTrusted else { return }
            if let prior {
                guard !prior.awaitingTerminalCallback else { return }
                if prior.incarnation == peer.peerID {
                    guard prior.attempts < maximumAutomaticInvitationsPerEpoch else {
                        transportDiagnostics.record("retry.budgetExhausted", session: session, peer: peer.peerID)
                        return
                    }
                }
            }
        }

        let now = reconnectClock()
        if let previous = lastInvitationUptimeByDeviceID[peer.deviceID],
           now < previous + invitationTimeoutWindow {
            lastConnectionEvent = "Waiting for prior invitation to retire: \(peer.displayName)"
            if origin == .discovery && peer.isTrusted {
                scheduleReconnect(to: peer)
            }
            return
        }
        guard reconnectTracker.beginConnecting(to: peer.deviceID, incarnation: peer.peerID) != nil else {
            return
        }
        var epoch: ReconnectEpoch
        if origin == .retry, let prior, prior.incarnation == peer.peerID {
            epoch = prior
        } else {
            epoch = ReconnectEpoch(incarnation: peer.peerID, attempts: 0, awaitingTerminalCallback: false)
        }
        epoch.attempts += 1
        epoch.awaitingTerminalCallback = true
        reconnectEpochByDeviceID[peer.deviceID] = epoch
        lastInvitationUptimeByDeviceID[peer.deviceID] = now
        recordReconnectState("invitation.pending.admitted", peer: peer.peerID)
        cancelReconnectRetry(for: peer.deviceID)

        lastConnectionEvent = "Inviting \(peer.displayName)"
        transportDiagnostics.record("invitation.outgoing", session: session, peer: peer.peerID)
        transport.invite(
            peer.peerID,
            context: SyncBatchPeerCapabilityCodec.productionInvitationContext,
            timeout: 12
        )
    }

    func recordLocalChange(
        entityType: SyncEntityType,
        entityID: String,
        operation: SyncOperation = .upsert,
        payload: Data,
        updatedAt: Date
    ) {
        guard applicationSyncEnabled else { return }
        let targetKey = targetMutationKey(entityType: entityType, entityID: entityID)
        let predecessor = targetMutationTails[targetKey]?.task
        let operationID = UUID()
        let operationTask = Task { @MainActor [weak self] in
            if let predecessor {
                await predecessor.value
            }
            guard let self else { return }
#if DEBUG
            await onOrdinaryTargetMutationReadyForTesting?()
#endif
            _ = await syncEngine.recordLocalChange(
                entityType: entityType,
                entityID: entityID,
                operation: operation,
                payload: payload,
                updatedAt: updatedAt
            )
            await updatePendingCount()
            await debouncedSender.schedule()
        }
        targetMutationTails[targetKey] = TargetMutationTail(
            operationID: operationID,
            task: operationTask
        )
        Task { @MainActor [weak self] in
            await operationTask.value
            guard let self,
                  targetMutationTails[targetKey]?.operationID == operationID else { return }
            targetMutationTails[targetKey] = nil
        }
    }

    func publishConflictResolutionChecked(_ payload: MyRAMSyncConflictPayload) async throws {
        try runtimeConfiguration.requireApplicationSync()
        guard payload.action == .resolved,
              let data = try? MyRAMSyncPayloadCoding.encode(payload) else {
            throw CheckedConflictPublicationError.queueAdmissionNotDurable
        }
        let targetKey = targetMutationKey(entityType: .conflict, entityID: payload.conflictID.uuidString)
        let predecessor = targetMutationTails[targetKey]?.task
        let operationID = UUID()
        let operation = Task { @MainActor [weak self] () throws -> Void in
            if let predecessor {
                await predecessor.value
            }
            guard let self else { throw CheckedConflictPublicationError.queueAdmissionNotDurable }
            try await self.performCheckedConflictPublication(payload: payload, data: data)
        }
        let tail = Task { @MainActor in
            _ = try? await operation.value
        }
        targetMutationTails[targetKey] = TargetMutationTail(operationID: operationID, task: tail)
        defer {
            if targetMutationTails[targetKey]?.operationID == operationID {
                targetMutationTails[targetKey] = nil
            }
        }
        try await operation.value
    }

    private func performCheckedConflictPublication(
        payload: MyRAMSyncConflictPayload,
        data: Data
    ) async throws {
        guard !recoveryRequested, !isOutboundSuspendedForRecovery else {
            throw CheckedConflictPublicationError.recoveryInProgress
        }
        checkedPublicationLeaseCount += 1
        defer {
            checkedPublicationLeaseCount -= 1
            pendingLegacyFlushAfterActiveSend = true
            Task { await requestLegacyFlush() }
        }
#if DEBUG
        await onCheckedPublicationLeaseAcquiredForTesting?()
#endif
        let admitted = await syncEngine.recordLocalChange(
            entityType: .conflict,
            entityID: payload.conflictID.uuidString,
            operation: .upsert,
            payload: data,
            updatedAt: payload.updatedAt
        )
        let snapshot = await syncEngine.queueSnapshot()
        let health = await syncEngine.queuePersistenceHealth()
        guard health == .healthy else {
            throw CheckedConflictPublicationError.queueAdmissionNotDurable
        }
        guard snapshot.pendingChanges.contains(admitted),
              let exact = snapshot.pendingChanges.first(where: {
                  $0.entityType == admitted.entityType && $0.entityID == admitted.entityID
              }),
              exact == admitted else {
            throw CheckedConflictPublicationError.queueAdmissionSuperseded
        }
        await updatePendingCount()
    }

    func flushPendingChanges() {
        flushAllOutboundWork()
    }

    func flushAllOutboundWork() {
        guard applicationSyncEnabled else { return }
        Task {
            await debouncedSender.flushNow()
            await onFlushLocalConvergenceRequested?()
            await flushUnsentBatches()
            await updatePendingCount()
        }
    }

    private func requestLegacyFlush() async {
        guard applicationSyncEnabled else { return }
        if isOutboundSuspendedForRecovery || recoveryRequested || checkedPublicationLeaseCount > 0 {
            outboundFlushRequestedWhileRecoverySuspended = true
            await updatePendingCount()
            return
        }

        if isFlushingLegacy {
            pendingLegacyFlushAfterActiveSend = true
            return
        }

        isFlushingLegacy = true
        pendingLegacyFlushAfterActiveSend = false

        let peers = await transport.connectedPeers()
        guard !peers.isEmpty else {
            await updatePendingCount()
            finishLegacyFlushAndSchedulePendingIfNeeded()
            return
        }

        guard checkedPublicationLeaseCount == 0, !recoveryRequested,
              let queuedEnvelope = await syncEngine.nextEnvelope(limit: Int.max) else {
            await updatePendingCount()
            finishLegacyFlushAndSchedulePendingIfNeeded()
            return
        }

        // The committed journal owns coupled body/marker work. Do not let a
        // legacy note snapshot or a later marker bypass its pending group.
        let envelope = ordinaryLegacyEnvelope(queuedEnvelope, to: peers)
        guard !isOutboundSuspendedForRecovery, !recoveryRequested, checkedPublicationLeaseCount == 0,
              !envelope.changes.isEmpty || !envelope.acknowledgedChangeIDs.isEmpty else {
            await updatePendingCount()
            finishLegacyFlushAndSchedulePendingIfNeeded()
            return
        }
        do {
            let payload = try JSONEncoder().encode(envelope)
            let data = try MultipeerSyncMessageCoding.encode(kind: .legacySyncEnvelope, payload: payload)
            try await sendTransportData(data, toPeers: peers, mode: .reliable)
            lastSyncAt = envelope.sentAt
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "Unable to sync nearby changes."
        }

        await updatePendingCount()
        finishLegacyFlushAndSchedulePendingIfNeeded()
    }

    private func sendTransportData(_ data: Data, toPeers peers: [MCPeerID], mode: MCSessionSendDataMode) async throws {
        try runtimeConfiguration.requireApplicationSync()
        transportDiagnostics.record("application.send", session: session, detail: "bytes=\(data.count)")
        try await transport.send(data, toPeers: peers, mode: mode)
    }

    func acceptLocalBatch(_ batch: SyncBatch) async throws {
        try runtimeConfiguration.requireApplicationSync()
        try validateDurableAdmission(batch)
        try await sendBatch(batch)
    }

    private func validateDurableAdmission(_ batch: SyncBatch) throws {
        let decision = SyncBatchTransportAdmissionPlanner.durableAdmission(
            deliveryRepresentation: SyncBatchDeliveryPartitionPlanner.classification(of: batch.changes),
            activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled
        )

        switch decision {
        case .admitV1, .admitV2, .admitV3:
            try SyncBatchAnchoredPayloadPolicy.validateOutbound(batch)
        case .reject:
            try SyncBatchAnchoredPayloadPolicy.validateOutbound(batch)
            preconditionFailure(
                "Planner rejected a batch that the lower-level payload policy admitted"
            )
        }
    }

    private func updatePendingCount() async {
        let legacyCount = await syncEngine.pendingChangeCount()
        let unsentSnapshot = unsentBatches.snapshot()
        let localConvergenceCount = localConvergencePendingCountProvider?() ?? 0
        var healthIssues = await pendingSyncHealthIssues(unsentHealth: unsentSnapshot.health)
        var transferCount = 0
        if let pinnedTextOutboundOwner {
            do { transferCount = try pinnedTextOutboundOwner.pendingCount() }
            catch {
                healthIssues.append(.init(domain: .legacy, description: "Pinned text outbound journal is unreadable."))
            }
        }
        pendingSyncStatus = PendingSyncStatus(
            legacyChanges: legacyCount + transferCount,
            unsentBatches: unsentSnapshot.pendingBatches.count,
            localConvergenceObligations: localConvergenceCount,
            healthIssues: healthIssues
        )
        pendingChangeCount = pendingSyncStatus.totalOutboundItems
    }

    private func pendingSyncHealthIssues(unsentHealth: PersistedQueueHealth) async -> [PendingSyncHealthIssue] {
        var issues: [PendingSyncHealthIssue] = []
        switch await syncEngine.queuePersistenceHealth() {
        case .healthy, .fileMissing:
            break
        case .corrupt:
            issues.append(PendingSyncHealthIssue(domain: .legacy, description: "Legacy pending queue is unreadable."))
        case .readFailed:
            issues.append(PendingSyncHealthIssue(domain: .legacy, description: "Legacy pending queue could not be read or saved."))
        }

        switch unsentHealth {
        case .healthy, .fileMissing:
            break
        case .corrupt:
            issues.append(PendingSyncHealthIssue(domain: .unsentBatches, description: "Unsent batch queue is unreadable."))
        case .unsupportedVersion:
            issues.append(PendingSyncHealthIssue(domain: .unsentBatches, description: "Unsent batch queue needs a newer app version."))
        case .unsupportedAnchoredPayload:
            issues.append(PendingSyncHealthIssue(
                domain: .unsentBatches,
                description: "Unsent batch queue contains unsupported anchored payloads."
            ))
        case .readFailed:
            issues.append(PendingSyncHealthIssue(domain: .unsentBatches, description: "Unsent batch queue could not be read or saved."))
        }
        return issues
    }

    private func scheduleReconnectIfPossible(for deviceID: String) {
        guard let peer = availablePeers.first(where: {
            $0.deviceID == deviceID && $0.isTrusted
        }) else { return }
        scheduleReconnect(to: peer)
    }

    private func scheduleReconnect(to peer: MyRAMDiscoveredPeer) {
        guard peer.isTrusted,
              reconnectRetryTasks[peer.deviceID] == nil,
              !reconnectTracker.isConnecting(to: peer.deviceID),
              !transport.hasConnectedPeer(peer.peerID) else { return }

        let epoch = reconnectEpochByDeviceID[peer.deviceID]
        if let epoch {
            guard !epoch.awaitingTerminalCallback else { return }
            if epoch.incarnation == peer.peerID {
                guard epoch.attempts < maximumAutomaticInvitationsPerEpoch else { return }
            }
        }
        // Backoff applies after an observed terminal callback. Regardless of
        // callback timing, no new attempt precedes the previous 12s MPC window.
        let retryOrdinal = epoch?.incarnation == peer.peerID ? epoch?.attempts ?? 0 : 0
        let backoff: UInt64
        if retryOrdinal >= 2 {
            backoff = max(reconnectRetryDelayNanoseconds, 2_000_000_000)
        } else if retryOrdinal == 1 {
            backoff = max(reconnectRetryDelayNanoseconds, 1_000_000_000)
        } else {
            backoff = reconnectRetryDelayNanoseconds
        }
        let remainingWindow = lastInvitationUptimeByDeviceID[peer.deviceID]
            .map { max(0, $0 + invitationTimeoutWindow - reconnectClock()) } ?? 0
        let delay = max(backoff, UInt64(ceil(remainingWindow * 1_000_000_000)))
        reconnectRetryTasks[peer.deviceID] = Task { @MainActor [weak self] in
            guard let self else { return }
            if delay > 0 {
                do {
                    try await self.reconnectSleeper(delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self.recordReconnectState("retry.wake", peer: peer.peerID)
            self.reconnectRetryTasks.removeValue(forKey: peer.deviceID)
            self.recordReconnectState("retry.removedBeforeInvite", peer: peer.peerID)
            guard self.availablePeers.contains(where: {
                $0.deviceID == peer.deviceID && $0.peerID == peer.peerID && $0.isTrusted
            }) else { return }
            self.invite(peer, origin: .retry)
        }
        recordReconnectState("retry.scheduled", peer: peer.peerID)
    }

    private func cancelReconnectRetry(for deviceID: String) {
        let peer = availablePeers.first { $0.deviceID == deviceID }?.peerID
        if let peer { recordReconnectState("retry.cancel.before", peer: peer) }
        reconnectRetryTasks.removeValue(forKey: deviceID)?.cancel()
        if let peer { recordReconnectState("retry.cancel.after", peer: peer) }
    }

#if DEBUG
    func scheduleReconnectForTesting(to peer: MyRAMDiscoveredPeer, delayNanoseconds: UInt64) {
        reconnectRetryDelayNanoseconds = delayNanoseconds
        if !availablePeers.contains(where: { $0.deviceID == peer.deviceID }) {
            availablePeers.append(peer)
        }
        scheduleReconnect(to: peer)
    }
#endif

    private func clearConnectingState(for peerID: MCPeerID, state: MCSessionState) {
        recordReconnectState("invitation.pending.terminal.before", peer: peerID)
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        let ownsPending = reconnectTracker.connectingAttempt(to: deviceID)?.incarnation == peerID
        reconnectTracker.finishConnecting(to: deviceID, incarnation: peerID)
        if var epoch = reconnectEpochByDeviceID[deviceID], epoch.incarnation == peerID {
            if state == .notConnected && ownsPending {
                epoch.awaitingTerminalCallback = false
                reconnectEpochByDeviceID[deviceID] = epoch
            } else if state == .connected {
                reconnectEpochByDeviceID.removeValue(forKey: deviceID)
            }
        }
        recordReconnectState("invitation.pending.terminal.after", peer: peerID)
    }

    private func recordReconnectState(
        _ event: String, peer: MCPeerID,
        callbackSession: MCSession? = nil, callbackState: MCSessionState? = nil
    ) {
        guard runtimeConfiguration.recordsTransportDiagnostics else { return }
        let deviceID = MyRAMPeerIdentity(peerID: peer).deviceID
        let attempt = reconnectTracker.connectingAttempt(to: deviceID)
        let fields: [String: Any] = [
            "pendingAttempt": attempt?.token.uuidString ?? "",
            "pendingPeerObject": attempt?.incarnation.map { String(describing: ObjectIdentifier($0)) } ?? "",
            "pendingPeerEqualsCallback": attempt?.incarnation == peer,
            "retryScheduled": reconnectRetryTasks[deviceID] != nil,
            "callbackSession": callbackSession.map { String(describing: ObjectIdentifier($0)) } ?? "",
            "callbackOwnsSession": callbackSession.map { $0 === session } ?? false,
            "callbackState": callbackState?.rawValue ?? -1
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys),
              let detail = String(data: data, encoding: .utf8) else { return }
        transportDiagnostics.record(event, session: session, peer: peer, detail: detail, owner: browser)
    }

    private func sendAcknowledgement(forChangeIDs changeIDs: Set<UUID>, to peerID: MCPeerID) async {
        guard !changeIDs.isEmpty else { return }

        let envelope = SyncEnvelope(
            senderDeviceID: syncEngine.deviceID,
            changes: [],
            acknowledgedChangeIDs: changeIDs.sorted { $0.uuidString < $1.uuidString }
        )

        do {
            let payload = try JSONEncoder().encode(envelope)
            let data = try MultipeerSyncMessageCoding.encode(kind: .legacySyncEnvelope, payload: payload)
            try await sendTransportData(data, toPeers: [peerID], mode: .reliable)
            await syncEngine.markAcknowledgementSent(changeIDs.sorted { $0.uuidString < $1.uuidString })
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "Unable to confirm nearby sync."
        }
    }

    private func sendBatch(_ batch: SyncBatch) async throws {
        do {
            try enqueueUnsentBatchDurably(batch)
            await updatePendingCount()
        } catch {
            await updatePendingCount()
            throw error
        }

        if isOutboundSuspendedForRecovery {
            outboundFlushRequestedWhileRecoverySuspended = true
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchSendDeferred,
                batchID: String(describing: batch.id),
                outcome: "recoverySuspended"
            )
            return
        }

        await flushUnsentBatches()
    }

    /// A pending transfer fences all later ordinary changes for its note. A
    /// protected note also needs a compatible current-session atomic baseline,
    /// even after the last transfer has been acknowledged.
    private func ordinaryWithheldNoteIDs(for peers: [MCPeerID]) -> Set<UUID>? {
        guard let owner = pinnedTextOutboundOwner else {
            return pinnedTextTransferActivationEnabled ? nil : []
        }
        let protectedPeer: MCPeerID? = if let peer = peers.first,
                                         permitsPinnedTextTransfer(with: peer, connectedPeers: peers) { peer } else { nil }
        do {
            let pending = try owner.pendingTransferNoteIDs()
            let protected = try owner.protectedTransferNoteIDs()
            guard let protectedPeer,
                  let state = bootstrapStateByPeerDeviceID[MyRAMPeerIdentity(peerID: protectedPeer).deviceID],
                  state.snapshot.pinnedTextSchemaVersion != nil else { return pending.union(protected) }
            let covered = state.snapshot.protectedNoteIDs
                .intersection(state.sequenceBaselineCoveredNoteIDs)
                .intersection(state.outboundAcknowledgedFormattingNoteIDs)
            return pending.union(protected.subtracting(covered))
        } catch {
            lastErrorMessage = "Unable to validate pinned text outbound ownership."
            return nil
        }
    }

    private func ordinaryLegacyEnvelope(_ envelope: SyncEnvelope, to peers: [MCPeerID]) -> SyncEnvelope {
        let withheld = ordinaryWithheldNoteIDs(for: peers)
        var predecessorMarkerIDs: Set<UUID> = []
        var fencedMarkerIDs: Set<UUID> = []
        if let owner = pinnedTextOutboundOwner {
            do {
                fencedMarkerIDs = try owner.fencedLegacyMarkerIDs(in: envelope.changes)
                if let withheld, !withheld.isEmpty, let peer = peers.first,
                   permitsPinnedTextTransfer(with: peer, connectedPeers: peers) {
                    predecessorMarkerIDs = try owner.legacyPredecessorMarkerIDs(in: envelope.changes)
                }
            } catch {
                lastErrorMessage = "Unable to validate legacy pinned text history."
                fencedMarkerIDs = Set(envelope.changes.filter { $0.entityType == .marker }.map(\.id))
            }
        }
        let changes = envelope.changes.filter { change in
            guard let withheld else { return false }
            if fencedMarkerIDs.contains(change.id) && !predecessorMarkerIDs.contains(change.id) { return false }
            guard !withheld.isEmpty else { return true }
            switch change.entityType {
            case .item:
                guard let noteID = UUID(uuidString: change.entityID) else { return false }
                return !withheld.contains(noteID)
            case .marker:
                guard let payload = try? MyRAMSyncPayloadCoding.decodePinnedThought(from: change.payload),
                      let noteID = payload.noteID else { return false }
                return !withheld.contains(noteID) || predecessorMarkerIDs.contains(change.id)
            case .conflict:
                guard let payload = try? MyRAMSyncPayloadCoding.decodeSyncConflict(from: change.payload),
                      let conflict = payload.conflict else { return false }
                if conflict.entityType == .folder { return true }
                guard let noteID = conflict.entityType == .note ? conflict.entityID : conflict.noteID else { return false }
                return !withheld.contains(noteID)
            case .collection, .attachment:
                return true
            }
        }
        // Apply the wire limit after eligibility, so a protected note's old
        // work cannot starve an eligible predecessor or an independent note.
        return SyncEnvelope(senderDeviceID: envelope.senderDeviceID, sentAt: envelope.sentAt,
                            changes: Array(changes.prefix(100)),
                            acknowledgedChangeIDs: Array(envelope.acknowledgedChangeIDs.prefix(100)))
    }

    private func sendQueuedBatch(
        _ batch: SyncBatch,
        connectedPeers: [MCPeerID]
    ) async -> Bool {
        guard let withheld = ordinaryWithheldNoteIDs(for: connectedPeers),
              withheld.isDisjoint(with: Set(batch.changes.map(\.noteID))) else { return false }
        var eligibilityExclusions: [String] = []
        let deliveryRepresentation =
            SyncBatchDeliveryPartitionPlanner.classification(of: batch.changes)
        let structuralMarkNoteID: UUID? = {
            guard deliveryRepresentation == .structuralMarkV3,
                  batch.changes.count == 1 else {
                return nil
            }
            return batch.changes[0].noteID
        }()
        let eligiblePeers = connectedPeers.filter { peerID in
            let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
            guard peerCapabilityRegistry.isBootstrapCapabilityResolved(
                forPeerDeviceID: deviceID
            ) else {
                eligibilityExclusions.append("\(deviceID):bootstrapCapabilityUnresolved")
                return false
            }
            guard peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                forPeerDeviceID: deviceID
            ) else { return true }
            guard let state = bootstrapStateByPeerDeviceID[deviceID] else {
                eligibilityExclusions.append("\(deviceID):bootstrapStateMissing")
                return false
            }
            guard state.permitsOrdinarySync(for: batch) else {
                eligibilityExclusions.append("\(deviceID):bootstrapBaselineUncovered")
                return false
            }
            if deliveryRepresentation == .structuralMarkV3 {
                guard let structuralMarkNoteID,
                      state.outboundAcknowledgedFormattingNoteIDs.contains(
                        structuralMarkNoteID
                      ) else {
                    eligibilityExclusions.append(
                        "\(deviceID):formattingBaselineNotAcknowledged"
                    )
                    return false
                }
            }
            return true
        }
        let plannerPeers = eligiblePeers.enumerated().map { index, peerID in
            let identity = MyRAMPeerIdentity(peerID: peerID)
            return SyncBatchTransportPeer(
                transportIndex: index,
                stableDeviceID: identity.deviceID,
                hasExplicitCurrentSessionV2Support:
                    peerCapabilityRegistry
                        .hasExplicitCurrentSessionV2Support(
                            forPeerDeviceID: identity.deviceID
                        ),
                hasExplicitCurrentSessionStructuralMarkSupport:
                    peerCapabilityRegistry
                        .hasExplicitCurrentSessionStructuralMarkSupport(
                            forPeerDeviceID: identity.deviceID
                        )
            )
        }
        let routing = SyncBatchTransportAdmissionPlanner.outboundRouting(
            deliveryRepresentation:
                SyncBatchDeliveryPartitionPlanner.classification(of: batch.changes),
            activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled,
            connectedPeers: plannerPeers
        )

        let recipients: [MCPeerID]
        switch routing {
        case .sendToAllConnectedPeers:
            recipients = eligiblePeers
        case .sendToPeer(let transportIndex):
            guard eligiblePeers.indices.contains(transportIndex) else {
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchSendDeferred,
                    batchID: String(describing: batch.id),
                    outcome: "invalidRoutingIndex"
                )
                return false
            }
            recipients = [eligiblePeers[transportIndex]]
        case .withhold(let reason):
            let reasonLabel = Self.routingWithholdReasonLabel(reason)
            let detail = eligibilityExclusions.isEmpty
                ? "none"
                : eligibilityExclusions.joined(separator: ",")
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchSendDeferred,
                batchID: String(describing: batch.id),
                itemCount: connectedPeers.count,
                outcome: "routingWithheld:\(reasonLabel)",
                detail: detail
            )
            Self.transportLogger.notice(
                "batch=\(batch.id.uuidString, privacy: .public) outcome=routingWithheld reason=\(reasonLabel, privacy: .public) connectedPeers=\(connectedPeers.count) eligiblePeers=\(eligiblePeers.count) exclusions=\(detail, privacy: .public)"
            )
            return false
        }

        guard !recipients.isEmpty else { return false }
        var reservations: [(peerID: MCPeerID, reservation: SyncBatchOutstandingDeliveryTracker.Reservation)] = []
        for peerID in recipients {
            let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
            if let reservation = outstandingBatchDeliveries.reserve(
                batch.id,
                forPeerDeviceID: deviceID
            ) {
                reservations.append((peerID, reservation))
            }
        }
        guard !reservations.isEmpty else {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchSendDeferred,
                batchID: String(describing: batch.id),
                itemCount: recipients.count,
                outcome: "awaitingAcknowledgement"
            )
            return true
        }

        let pendingRecipients = reservations.map(\.peerID)
        let recipientDeviceIDs = reservations.map(\.reservation.peerDeviceID)
        let recipientLabel = recipientDeviceIDs.joined(separator: ",")
        Self.transportLogger.notice(
            "batch=\(batch.id.uuidString, privacy: .public) outcome=sendAttempted targetPeers=\(recipientLabel, privacy: .public)"
        )
        for deviceID in recipientDeviceIDs {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchSendStarted,
                batchID: String(describing: batch.id),
                peerDeviceID: deviceID,
                itemCount: batch.changes.count
            )
        }

        do {
            let data = try MultipeerSyncMessageCoding.encodeBatch(batch)
            try await sendTransportData(data, toPeers: pendingRecipients, mode: .reliable)
            for deviceID in recipientDeviceIDs {
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchSendSucceeded,
                    batchID: String(describing: batch.id),
                    peerDeviceID: deviceID,
                    itemCount: batch.changes.count,
                    outcome: "awaitingAcknowledgement"
                )
            }
            Self.transportLogger.notice(
                "batch=\(batch.id.uuidString, privacy: .public) outcome=sendSucceededAwaitingAcknowledgement targetPeers=\(recipientLabel, privacy: .public)"
            )
            lastSyncAt = batch.createdAt
            lastErrorMessage = nil
            return true
        } catch {
            let errorDescription = String(reflecting: error)
            for entry in reservations {
                outstandingBatchDeliveries.release(entry.reservation)
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchSendFailed,
                    batchID: String(describing: batch.id),
                    peerDeviceID: entry.reservation.peerDeviceID,
                    itemCount: batch.changes.count,
                    outcome: "transportFailed",
                    detail: errorDescription
                )
            }
            Self.transportLogger.error(
                "batch=\(batch.id.uuidString, privacy: .public) outcome=sendFailed targetPeers=\(recipientLabel, privacy: .public) error=\(errorDescription, privacy: .public)"
            )
            lastErrorMessage = "Unable to sync nearby batch changes."
            return false
        }
    }

    private func isIntentionallyWithheldBootstrapBatch(
        _ batch: SyncBatch,
        connectedPeers: [MCPeerID]
    ) -> Bool {
        guard !connectedPeers.isEmpty else { return false }
        return connectedPeers.allSatisfy { peerID in
            let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
            guard peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                forPeerDeviceID: deviceID
            ), let state = bootstrapStateByPeerDeviceID[deviceID] else {
                return false
            }
            return state.intentionallyWithholdsOrdinarySync(for: batch)
        }
    }

    private func isIntentionallyWithheldStructuralMarkBatch(
        _ batch: SyncBatch,
        connectedPeers: [MCPeerID]
    ) -> Bool {
        guard SyncBatchDeliveryPartitionPlanner.classification(of: batch.changes)
                == .structuralMarkV3,
              !connectedPeers.isEmpty else {
            return false
        }
        let structurallyCapablePeerCount = connectedPeers.reduce(into: 0) { count, peerID in
            let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
            if peerCapabilityRegistry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: deviceID
            ) {
                count += 1
            }
        }
        return structurallyCapablePeerCount != 1
    }

    private func flushUnsentBatches() async {
        guard applicationSyncEnabled else { return }
        if isOutboundSuspendedForRecovery {
            outboundFlushRequestedWhileRecoverySuspended = true
            await updatePendingCount()
            return
        }

        await flushPinnedTextTransfers()
        guard !unsentBatches.isEmpty else { return }
        let connectedPeers = await transport.connectedPeers()

        for batch in unsentBatches.pendingBatches {
            guard let withheld = ordinaryWithheldNoteIDs(for: connectedPeers) else { return }
            if !withheld.isDisjoint(with: Set(batch.changes.map(\.noteID))) { continue }
            if await sendQueuedBatch(batch, connectedPeers: connectedPeers) {
                continue
            }
            if isIntentionallyWithheldBootstrapBatch(batch, connectedPeers: connectedPeers)
                || isIntentionallyWithheldStructuralMarkBatch(
                    batch,
                    connectedPeers: connectedPeers
                ) {
                continue
            }
            break
        }
    }

    private func enqueueUnsentBatchDurably(_ batch: SyncBatch) throws {
        do {
            try unsentBatches.enqueueDurably(batch)
        } catch {
            lastErrorMessage = "Unable to update the unsent batch queue."
            throw error
        }
    }

    private func handleBatchAcknowledgement(
        _ acknowledgement: SyncBatchAcknowledgement,
        from peerID: MCPeerID
    ) async {
        let peerDeviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        MyRAMSyncBenchmarkTelemetry.shared.record(
            .batchAcknowledgementReceived,
            batchID: String(describing: acknowledgement.batchID),
            peerDeviceID: peerDeviceID
        )
        let wasQueued = unsentBatches.contains(acknowledgement.batchID)
        do {
            try unsentBatches.removeBatches(withIDs: [acknowledgement.batchID])
            outstandingBatchDeliveries.release(acknowledgement.batchID)
            let didDequeue = wasQueued && !unsentBatches.contains(acknowledgement.batchID)
            await updatePendingCount()
            if didDequeue {
                Self.transportLogger.notice(
                    "batch=\(acknowledgement.batchID.uuidString, privacy: .public) outcome=acknowledgementDequeued peer=\(peerDeviceID, privacy: .public)"
                )
            } else {
                Self.transportLogger.notice(
                    "batch=\(acknowledgement.batchID.uuidString, privacy: .public) outcome=acknowledgementIgnoredNotQueued peer=\(peerDeviceID, privacy: .public)"
                )
            }
            if didDequeue {
                await onFlushLocalConvergenceRequested?()
                await flushUnsentBatches()
                if await syncEngine.pendingChangeCount() > 0 {
                    await requestLegacyFlush()
                }
            }
        } catch {
            lastErrorMessage = "Unable to update the unsent batch queue."
            await updatePendingCount()
        }
    }

    private static func routingWithholdReasonLabel(
        _ reason: SyncBatchOutboundRoutingDecision.WithholdReason
    ) -> String {
        switch reason {
        case .noConnectedPeers: "noConnectedPeers"
        case .anchoredPayloadDisabled: "anchoredPayloadDisabled"
        case .structuralMarkPayloadDisabled: "structuralMarkPayloadDisabled"
        case .requiresExactlyOneConnectedPeer: "requiresExactlyOneConnectedPeer"
        case .requiresExactlyOneStructuralMarkCapablePeer:
            "requiresExactlyOneStructuralMarkCapablePeer"
        case .peerLacksExplicitCurrentSessionV2Support: "peerLacksExplicitCurrentSessionV2Support"
        case .peerLacksExplicitCurrentSessionStructuralMarkSupport:
            "peerLacksExplicitCurrentSessionStructuralMarkSupport"
        case .mixedBodyOperationRepresentations: "mixedBodyOperationRepresentations"
        }
    }

    private func enqueueBatchAcknowledgement(
        batchID: SyncBatchID,
        peerDeviceID: String
    ) async {
        acknowledgementOutbox.enqueue(batchID, forPeerDeviceID: peerDeviceID)
        await flushBatchAcknowledgements(forPeerDeviceID: peerDeviceID)
    }

    private func flushBatchAcknowledgements(forPeerDeviceID peerDeviceID: String) async {
        let connectedPeers = await transport.connectedPeers()
        guard let peerID = connectedPeers.first(where: {
            MyRAMPeerIdentity(peerID: $0).deviceID == peerDeviceID
        }) else {
            for batchID in acknowledgementOutbox.pendingBatchIDs(forPeerDeviceID: peerDeviceID) {
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchAcknowledgementDeferred,
                    batchID: String(describing: batchID),
                    peerDeviceID: peerDeviceID,
                    outcome: "peerNotConnected"
                )
            }
            return
        }

        for batchID in acknowledgementOutbox.pendingBatchIDs(forPeerDeviceID: peerDeviceID) {
            do {
                let payload = try JSONEncoder().encode(SyncBatchAcknowledgement(batchID: batchID))
                let data = try MultipeerSyncMessageCoding.encode(
                    kind: .batchAcknowledgement,
                    payload: payload
                )
                try await sendTransportData(data, toPeers: [peerID], mode: .reliable)
                acknowledgementOutbox.remove(batchID, forPeerDeviceID: peerDeviceID)
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchAcknowledgementSent,
                    batchID: String(describing: batchID),
                    peerDeviceID: peerDeviceID
                )
            } catch {
                let peerStillConnected = await transport.connectedPeers().contains {
                    MyRAMPeerIdentity(peerID: $0).deviceID == peerDeviceID
                }
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    peerStillConnected ? .batchAcknowledgementSendFailed : .batchAcknowledgementDeferred,
                    batchID: String(describing: batchID),
                    peerDeviceID: peerDeviceID,
                    outcome: peerStillConnected ? "transportFailed" : "peerDisconnectedDuringSend"
                )
                return
            }
        }
    }

    private func enqueueIncomingBatch(_ batch: SyncBatch, from peerID: MCPeerID) {
        let peerDeviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        guard pendingBatchReceives.begin(batch.id) else {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchCaptureCompleted,
                batchID: String(describing: batch.id),
                peerDeviceID: peerDeviceID,
                outcome: "duplicatePendingReceive"
            )
            return
        }

        pendingIncomingBatchWork.append(IncomingBatchWork(batch: batch, peerID: peerID))
        guard !isProcessingIncomingBatchWork else { return }

        isProcessingIncomingBatchWork = true
        Task { @MainActor [weak self] in
            await self?.processIncomingBatchWork()
        }
    }

    private func processIncomingBatchWork() async {
        while !pendingIncomingBatchWork.isEmpty {
            let work = pendingIncomingBatchWork.removeFirst()
            let peerDeviceID = MyRAMPeerIdentity(peerID: work.peerID).deviceID
            let captured = await onDurablyCaptureIncomingBatch?(work.batch) ?? false
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchCaptureCompleted,
                batchID: String(describing: work.batch.id),
                peerDeviceID: peerDeviceID,
                outcome: captured ? "captured" : "notCaptured"
            )
            if captured {
                acknowledgementPeerByRemoteBatchID[work.batch.id] = peerDeviceID
                let disposition = await onBatchReceived?(work.batch) ?? (work.batch.changes.isEmpty
                    ? .acknowledgementPermitted : .acknowledgementDeferred)
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchConvergenceCompleted,
                    batchID: String(describing: work.batch.id),
                    peerDeviceID: peerDeviceID,
                    outcome: String(describing: disposition)
                )
                if disposition == .acknowledgementPermitted {
                    lastSyncAt = work.batch.createdAt
                    await retainCompletedRemoteBatchAcknowledgements([work.batch.id])
                }
            }

            pendingBatchReceives.finish(work.batch.id)
            rememberTrustedPeer(work.peerID)
            lastConnectionEvent = "Received sync from \(displayName(for: work.peerID))"
            await updatePendingCount()
        }

        isProcessingIncomingBatchWork = false
    }

    private func beginBootstrap(to peerID: MCPeerID) async {
        guard applicationSyncEnabled else { return }
        let identity = MyRAMPeerIdentity(peerID: peerID)
        guard peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
            forPeerDeviceID: identity.deviceID
        ) else {
            bootstrapRetryTasks.removeValue(forKey: identity.deviceID)?.cancel()
            bootstrapStateByPeerDeviceID.removeValue(forKey: identity.deviceID)
            return
        }
        if let state = bootstrapStateByPeerDeviceID[identity.deviceID] {
            guard !state.ordinarySyncReady else { return }
            scheduleBootstrapRetryIfNeeded(to: peerID, expectedSnapshotID: state.snapshotID)
            return
        }
        guard bootstrapPreparationPeerDeviceIDs.insert(identity.deviceID).inserted else { return }
        defer { bootstrapPreparationPeerDeviceIDs.remove(identity.deviceID) }
        guard let buildBootstrapSnapshot else {
            lastErrorMessage = "Unable to prepare nearby bootstrap state."
            return
        }
        // A changing capture gets a bounded retry; it never publishes a stale generation.
        for _ in 0..<3 {
            let firstPreflight = await prepareBootstrapLocalOwnership()
#if DEBUG
            await onBootstrapOwnershipPreflightCompletedForTesting?()
#endif
            switch firstPreflight {
            case .ready: break
            case .retryablePending:
                scheduleBootstrapPreflightRetry(to: peerID)
                lastErrorMessage = "Nearby bootstrap is waiting for local sync ownership."
                return
            case .terminal:
                bootstrapRetryTasks.removeValue(forKey: identity.deviceID)?.cancel()
                bootstrapPreflightRetryAttemptByPeerDeviceID[identity.deviceID] = nil
                lastErrorMessage = "Unable to prepare nearby bootstrap state."
                return
            }
            do {
                let protectedCapable = await permitsPinnedTextTransfer(with: peerID)
                let formattingCapable = peerCapabilityRegistry
                    .hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: identity.deviceID)
                let candidateOwnership = try SyncPeerBootstrapOwnershipCandidate(
                    unsentSnapshot: unsentBatches.snapshot(),
                    localObligationSnapshot: localBootstrapOwnershipSnapshot()
                )
                let protectedBuilder = buildProtectedBootstrapSnapshot ?? { throw SyncPeerBootstrapError.incompatiblePinnedTextBootstrapSchema }
                let candidateBaseSnapshot = protectedCapable ? try protectedBuilder() : try buildBootstrapSnapshot()
                let candidateSnapshot = (formattingCapable
                    ? candidateBaseSnapshot : candidateBaseSnapshot.withoutFormattingPayload())
                    .attachingOrdinaryHistoryCoverage(
                        for: candidateOwnership,
                        includeStructuralMarks: formattingCapable
                    )
#if DEBUG
                await onBootstrapCandidateCapturedForTesting?()
#else
                await Task.yield()
#endif
                switch await prepareBootstrapLocalOwnership() {
                case .ready: break
                case .retryablePending:
                    scheduleBootstrapPreflightRetry(to: peerID)
                    lastErrorMessage = "Nearby bootstrap is waiting for local sync ownership."
                    return
                case .terminal:
                    bootstrapRetryTasks.removeValue(forKey: identity.deviceID)?.cancel()
                    bootstrapPreflightRetryAttemptByPeerDeviceID[identity.deviceID] = nil
                    lastErrorMessage = "Unable to prepare nearby bootstrap state."
                    return
                }
                guard applicationSyncEnabled,
                      peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                        forPeerDeviceID: identity.deviceID
                      ), formattingCapable == peerCapabilityRegistry
                        .hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: identity.deviceID)
                else { return }
                guard protectedCapable == (await permitsPinnedTextTransfer(with: peerID)) else { continue }
                let capturedOwnership = try SyncPeerBootstrapOwnershipCandidate(
                    unsentSnapshot: unsentBatches.snapshot(),
                    localObligationSnapshot: localBootstrapOwnershipSnapshot()
                )
                let baseSnapshot = protectedCapable ? try protectedBuilder() : try buildBootstrapSnapshot()
                let snapshot = (formattingCapable ? baseSnapshot : baseSnapshot.withoutFormattingPayload())
                    .attachingOrdinaryHistoryCoverage(
                        for: capturedOwnership,
                        includeStructuralMarks: formattingCapable
                    )
                guard candidateOwnership == capturedOwnership,
                      candidateSnapshot.folders == snapshot.folders,
                      candidateSnapshot.notes == snapshot.notes,
                      candidateSnapshot.pendingTransferBaselineNoteIDs == snapshot.pendingTransferBaselineNoteIDs,
                      candidateSnapshot.historyCoverage == snapshot.historyCoverage else { continue }
                bootstrapPreflightRetryAttemptByPeerDeviceID[identity.deviceID] = nil
                bootstrapStateByPeerDeviceID[identity.deviceID] = SyncPeerBootstrapPendingState(
                    snapshot: snapshot, ownershipCandidate: capturedOwnership,
                    withheldHistoricalBatchIDs: [], ordinarySyncReady: false, retryAttempt: 0
                )
                await attemptBootstrapSnapshotTransmission(to: peerID, expectedSnapshotID: snapshot.id)
                return
            } catch {
                lastErrorMessage = "Unable to prepare nearby bootstrap state."
                return
            }
        }
        scheduleBootstrapPreflightRetry(to: peerID)
        lastErrorMessage = "Nearby bootstrap is waiting for stable local sync ownership."
    }

    private func prepareBootstrapLocalOwnership()
        async -> SyncBootstrapLocalOwnershipPreparationResult
    {
        if let onPrepareLocalOwnershipForBootstrap {
            return await onPrepareLocalOwnershipForBootstrap()
        }
        await onFlushLocalConvergenceRequested?()
        return (localConvergencePendingCountProvider?() ?? 0) == 0
            ? .ready
            : .retryablePending
    }

    private func scheduleBootstrapPreflightRetry(to peerID: MCPeerID) {
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
        guard bootstrapStateByPeerDeviceID[deviceID] == nil,
              peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                forPeerDeviceID: deviceID
              ) else {
            return
        }

        let attempt =
            bootstrapPreflightRetryAttemptByPeerDeviceID[deviceID] ?? 0
        guard attempt < bootstrapPreflightRetryDelayNanoseconds.count else {
            lastErrorMessage = "Nearby bootstrap local ownership preparation timed out."
            return
        }
        let delay = bootstrapPreflightRetryDelayNanoseconds[min(
            attempt,
            bootstrapPreflightRetryDelayNanoseconds.count - 1
        )]
        bootstrapPreflightRetryAttemptByPeerDeviceID[deviceID] = attempt + 1
        bootstrapRetryTasks[deviceID] = Task { @MainActor [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.bootstrapRetryTasks.removeValue(forKey: deviceID)
            guard (await self.transport.connectedPeers()).contains(peerID),
                  self.peerCapabilityRegistry
                    .hasExplicitCurrentSessionBootstrapV1Support(
                        forPeerDeviceID: deviceID
                    ) else {
                self.bootstrapPreflightRetryAttemptByPeerDeviceID[deviceID] = nil
                return
            }
            await self.beginBootstrap(to: peerID)
        }
    }

    private func localBootstrapOwnershipSnapshot() -> FileBackedSyncBatchQueueSnapshot {
        localBootstrapOwnershipSnapshotProvider?()
            ?? FileBackedSyncBatchQueueSnapshot(pendingBatches: [], health: .healthy)
    }

    private func attemptBootstrapSnapshotTransmission(
        to peerID: MCPeerID,
        expectedSnapshotID: UUID
    ) async {
        let identity = MyRAMPeerIdentity(peerID: peerID)
        guard (await transport.connectedPeers()).contains(peerID),
              peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                forPeerDeviceID: identity.deviceID
              ),
              var state = bootstrapStateByPeerDeviceID[identity.deviceID],
              state.snapshotID == expectedSnapshotID,
              !state.ordinarySyncReady else {
            return
        }

        if state.snapshot.pinnedTextSchemaVersion != nil {
            guard await permitsPinnedTextTransfer(with: peerID),
                  let current = bootstrapStateByPeerDeviceID[identity.deviceID],
                  current.snapshotID == expectedSnapshotID, !current.ordinarySyncReady else { return }
            state = current
        }
        let maximumAttempts = bootstrapRetryDelayNanoseconds.count + 1
        guard state.retryAttempt < maximumAttempts else {
            bootstrapRetryTasks.removeValue(forKey: identity.deviceID)?.cancel()
            lastErrorMessage = "Nearby bootstrap acknowledgement timed out."
            return
        }

        state.retryAttempt += 1
        bootstrapStateByPeerDeviceID[identity.deviceID] = state

        do {
            let payload = try JSONEncoder().encode(state.snapshot)
            let data = try MultipeerSyncMessageCoding.encode(
                kind: state.snapshot.wireKind,
                payload: payload
            )
            try await sendTransportData(data, toPeers: [peerID], mode: .reliable)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = "Unable to send nearby bootstrap state."
        }

        scheduleBootstrapRetryIfNeeded(
            to: peerID,
            expectedSnapshotID: expectedSnapshotID
        )
    }

    private func scheduleBootstrapRetryIfNeeded(
        to peerID: MCPeerID,
        expectedSnapshotID: UUID
    ) {
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
        guard let state = bootstrapStateByPeerDeviceID[deviceID],
              state.snapshotID == expectedSnapshotID,
              !state.ordinarySyncReady else {
            return
        }
        guard state.retryAttempt > 0,
              state.retryAttempt <= bootstrapRetryDelayNanoseconds.count else {
            lastErrorMessage = "Nearby bootstrap acknowledgement timed out."
            return
        }

        let delay = bootstrapRetryDelayNanoseconds[state.retryAttempt - 1]
        bootstrapRetryTasks[deviceID] = Task { @MainActor [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.bootstrapRetryTasks.removeValue(forKey: deviceID)
            await self.attemptBootstrapSnapshotTransmission(
                to: peerID,
                expectedSnapshotID: expectedSnapshotID
            )
        }
    }

    private func receiveBootstrapSnapshot(
        _ snapshot: SyncPeerBootstrapSnapshot,
        from peerID: MCPeerID
    ) async {
        guard let applyBootstrapSnapshot else { return }
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        if snapshot.pinnedTextSchemaVersion != nil {
            guard await permitsPinnedTextTransfer(with: peerID) else { return }
            await completePinnedTextTransfersRepresented(in: snapshot, from: peerID)
        }
        inboundProtectedBootstrapNoteIDsByPeerDeviceID[deviceID] = nil
        let formattingCapable =
            peerCapabilityRegistry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: deviceID
            )

        if let retained = pendingReceivedBootstrapByPeerDeviceID[deviceID],
           retained.snapshot.id != snapshot.id {
            pendingReceivedBootstrapByPeerDeviceID.removeValue(forKey: deviceID)
        }

        let disposition: SyncPeerBootstrapApplyDisposition
        do {
            disposition = try applyBootstrapSnapshot(snapshot)
        } catch {
            lastErrorMessage = "Unable to apply nearby bootstrap state."
            return
        }

        if disposition.presentationRefreshRequired {
            onBootstrapPresentationRefresh?()
        }
        if formattingCapable {
            inboundFormattingBaselineCoveredNoteIDsByPeerDeviceID[deviceID] =
                disposition.coveredFormattingNoteIDs
        } else {
            inboundFormattingBaselineCoveredNoteIDsByPeerDeviceID[deviceID] = nil
        }
        if snapshot.pinnedTextSchemaVersion != nil {
            inboundProtectedBootstrapNoteIDsByPeerDeviceID[deviceID] = snapshot.protectedNoteIDs
                .intersection(disposition.coveredNoteIDs)
                .intersection(disposition.coveredFormattingNoteIDs)
        }
        let acknowledgement = SyncPeerBootstrapAcknowledgement(
            snapshotID: snapshot.id,
            coveredBatchIDs: disposition.coveredBatchIDs,
            coveredNoteIDs: disposition.coveredNoteIDs,
            coveredFormattingNoteIDs:
                formattingCapable
                    ? disposition.coveredFormattingNoteIDs
                    : nil,
            coveredFormattingBatchIDs:
                formattingCapable
                    ? disposition.coveredFormattingBatchIDs
                    : nil,
            coveredLegacyNoteIDs: snapshot.pinnedTextSchemaVersion != nil && formattingCapable
                ? disposition.coveredLegacyNoteIDs : nil
        )

        let requiredNoteIDs = Set(snapshot.notes.map(\.id))
        if requiredNoteIDs.isSubset(of: disposition.coveredNoteIDs) {
            pendingReceivedBootstrapByPeerDeviceID.removeValue(forKey: deviceID)
        } else {
            pendingReceivedBootstrapByPeerDeviceID[deviceID] = PendingReceivedBootstrap(
                snapshot: snapshot,
                peerID: peerID,
                coveredNoteIDs: disposition.coveredNoteIDs
            )
        }

        do {
            let payload = try JSONEncoder().encode(acknowledgement)
            let data = try MultipeerSyncMessageCoding.encode(
                kind: snapshot.acknowledgementWireKind,
                payload: payload
            )
            try await sendTransportData(data, toPeers: [peerID], mode: .reliable)
        } catch {
            lastErrorMessage = "Unable to confirm nearby bootstrap state."
            return
        }

        for batchID in acknowledgement.coveredBatchIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchAcknowledgementSent, batchID: batchID.uuidString,
                peerDeviceID: deviceID, outcome: "bootstrapCoverage",
                detail: acknowledgement.benchmarkDetail
            )
        }
        lastErrorMessage = nil
        await onResumeIncomingAfterBootstrap?()
    }

    private func handleBootstrapAcknowledgement(
        _ acknowledgement: SyncPeerBootstrapAcknowledgement,
        from peerID: MCPeerID,
        protectedWire: Bool = false
    ) async {
        guard applicationSyncEnabled else { return }
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        if protectedWire { guard await permitsPinnedTextTransfer(with: peerID) else { return } }
        guard peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
            forPeerDeviceID: deviceID
        ), var state = bootstrapStateByPeerDeviceID[deviceID],
              state.snapshotID == acknowledgement.snapshotID,
              protectedWire == (state.snapshot.pinnedTextSchemaVersion != nil) else { return }

        let formattingCapable = peerCapabilityRegistry
            .hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: deviceID)
        let requiredNoteIDs = Set(state.snapshot.notes.map(\.id))
        let coveredNoteIDs = acknowledgement.coveredNoteIDs ?? []
        let formattingNoteIDs = acknowledgement.coveredFormattingNoteIDs ?? []
        let formattingBatchIDs = acknowledgement.coveredFormattingBatchIDs ?? []
        let protectedCoverage = state.snapshot.protectedNoteIDs.intersection(coveredNoteIDs).intersection(formattingNoteIDs)
        let fullLegacyCoverage = acknowledgement.coveredLegacyNoteIDs ?? []
        guard fullLegacyCoverage.isSubset(of: protectedCoverage),
              protectedWire || acknowledgement.coveredLegacyNoteIDs == nil,
              acknowledgement.coveredBatchIDs.isSubset(of: state.coveredBatchIDs),
              formattingBatchIDs.isSubset(of: state.coveredFormattingBatchIDs),
              coveredNoteIDs.isSubset(of: requiredNoteIDs),
              formattingNoteIDs.isSubset(of: coveredNoteIDs),
              formattingCapable || (formattingNoteIDs.isEmpty && formattingBatchIDs.isEmpty) else {
            return
        }

        // Each dimension releases only its own represented, dependency-safe history.
        let compatibleBatchIDs = acknowledgement.coveredBatchIDs.intersection(state.coveredBatchIDs)
        let coveredBatchIDs = compatibleBatchIDs.union(
            formattingBatchIDs.intersection(state.coveredFormattingBatchIDs)
        )
        let acknowledgedCoverage = state.snapshot.historyCoverage.filter {
            coveredBatchIDs.contains($0.batchID)
        }
        guard acknowledgedCoverage.allSatisfy({ coverage in
            coverage.noteIDs.isSubset(of: coveredNoteIDs)
                && (coverage.structuralMarkOnly != true
                    || coverage.noteIDs.isSubset(of: formattingNoteIDs))
        }) else {
            lastErrorMessage = "Nearby bootstrap did not establish the acknowledged baseline."
            return
        }

        do {
            let currentOwnership = try SyncPeerBootstrapOwnershipCandidate(
                unsentSnapshot: unsentBatches.snapshot(),
                localObligationSnapshot: localBootstrapOwnershipSnapshot()
            )
            for batchID in coveredBatchIDs {
                guard state.frozenBatch(for: batchID) != nil else {
                    lastErrorMessage = "Nearby bootstrap acknowledgement did not match frozen local ownership."
                    return
                }
            }
            for batch in currentOwnership.canonicalBatches where coveredBatchIDs.contains(batch.id) {
                guard state.frozenBatch(for: batch.id) == batch else {
                    lastErrorMessage = "Nearby bootstrap acknowledgement did not match frozen local ownership."
                    return
                }
            }
            try unsentBatches.removeBatchesForBootstrapAcknowledgement(withIDs: coveredBatchIDs)
            if !coveredBatchIDs.isDisjoint(with: state.frozenLocalObligationBatchIDs.union(
                currentOwnership.localObligationBatchIDs
            )) {
                guard let removeLocalBootstrapOwnership else {
                    lastErrorMessage = "Unable to update pending local sync queue."
                    await updatePendingCount()
                    return
                }
                try removeLocalBootstrapOwnership(coveredBatchIDs)
            }
            let remainingOwnership = try SyncPeerBootstrapOwnershipCandidate(
                unsentSnapshot: unsentBatches.snapshot(),
                localObligationSnapshot: localBootstrapOwnershipSnapshot()
            )
            guard remainingOwnership.batchIDs.isDisjoint(with: coveredBatchIDs) else {
                lastErrorMessage = "Unable to update pending local sync queue."
                return
            }
            outstandingBatchDeliveries.release(coveredBatchIDs)
        } catch {
            lastErrorMessage = "Unable to update pending sync queues."
            return
        }

        state.recordSequenceBaselineCoverage(coveredNoteIDs)
        state.recordAcknowledgement(
            compatibleBatchIDs: compatibleBatchIDs,
            formattingBatchIDs: formattingBatchIDs,
            formattingNoteIDs: formattingNoteIDs
        )
        for batchID in coveredBatchIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchAcknowledgementReceived, batchID: batchID.uuidString,
                peerDeviceID: deviceID, outcome: "bootstrapOwnershipReleased",
                detail: acknowledgement.benchmarkDetail
            )
        }
        state.ordinarySyncReady = requiredNoteIDs.isSubset(of: state.sequenceBaselineCoveredNoteIDs)
            && (!formattingCapable
                || requiredNoteIDs.isSubset(of: state.outboundAcknowledgedFormattingNoteIDs))
        if state.ordinarySyncReady {
            bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
            lastErrorMessage = nil
        } else {
            lastErrorMessage = "Nearby bootstrap has not established every note baseline."
        }
        bootstrapStateByPeerDeviceID[deviceID] = state
        if protectedWire, let owner = pinnedTextOutboundOwner {
            do {
                // Sequence coverage no longer implies equal pins: only the peer's
                // exact committed projection proves it holds these marker states.
                try owner.retireCoveredLegacyMarkerHistory(snapshot: state.snapshot, protectedNoteIDs: fullLegacyCoverage)
                let queue = await syncEngine.queueSnapshot()
                let covered = owner.coveredLegacyChangeIDs(in: queue.pendingChanges, snapshot: state.snapshot,
                    protectedNoteIDs: fullLegacyCoverage, fullNoteIDs: fullLegacyCoverage)
                try await retireCoveredLegacyChanges(covered)
            } catch {
                lastErrorMessage = "Unable to durably retire covered legacy history."
                await updatePendingCount()
                return
            }
        }
        await updatePendingCount()
        await flushUnsentBatches()
        await onFlushLocalConvergenceRequested?()
        if protectedWire { await requestLegacyFlush() }
    }

    private func retireCoveredLegacyChanges(_ ids: Set<UUID>) async throws {
        // A failed previous dequeue can have removed entries from memory
        // without persisting them. Empty IDs alone must not release the group.
        let health = await syncEngine.queuePersistenceHealth()
        guard health == .healthy || (health == .fileMissing && ids.isEmpty),
              !recoveryRequested, !isOutboundSuspendedForRecovery else {
            throw CheckedConflictPublicationError.queueAdmissionNotDurable
        }
        guard !ids.isEmpty else { return }
        let acknowledged = await syncEngine.acknowledgeChanges(Array(ids))
        guard await syncEngine.queuePersistenceHealth() == .healthy,
              (await syncEngine.queueSnapshot()).pendingChanges.allSatisfy({ !ids.contains($0.id) }) else {
            throw CheckedConflictPublicationError.queueAdmissionNotDurable
        }
        if !acknowledged.isEmpty { await onLocalChangesAcknowledged?(acknowledged) }
    }

    private func sendBootstrapCapabilityAnnouncement(to peerID: MCPeerID) async {
        guard applicationSyncEnabled else { return }
        do {
            let payload = try JSONEncoder().encode(SyncPeerBootstrapCapabilityAnnouncement(
                pinnedTextTransferSchemaVersion: canUsePinnedTextTransfer
                    ? SyncPinnedTextTransferTransportCapability.schemaVersion : nil))
            let data = try MultipeerSyncMessageCoding.encode(
                kind: .bootstrapCapability,
                payload: payload
            )
            try await sendTransportData(data, toPeers: [peerID], mode: .reliable)
        } catch {
            lastErrorMessage = "Unable to announce nearby bootstrap capability."
        }
    }

    func resumeBootstrapAfterConflictResolution() async {
        guard applicationSyncEnabled else { return }
        let connectedPeers = await transport.connectedPeers()
        let connectedDeviceIDs = Set(
            connectedPeers.map { MyRAMPeerIdentity(peerID: $0).deviceID }
        )
        let pending = pendingReceivedBootstrapByPeerDeviceID
            .filter { connectedDeviceIDs.contains($0.key) }
            .map(\.value)

        for entry in pending {
            await receiveBootstrapSnapshot(entry.snapshot, from: entry.peerID)
        }
    }

    private func handlePeerDisconnect(peerDeviceID: String) {
        bootstrapCapabilityResolutionTasks.removeValue(forKey: peerDeviceID)?.cancel()
        bootstrapRetryTasks.removeValue(forKey: peerDeviceID)?.cancel()
        bootstrapPreflightRetryAttemptByPeerDeviceID[peerDeviceID] = nil
        outstandingBatchDeliveries.invalidateSession(forPeerDeviceID: peerDeviceID)
        outstandingPinnedTextTransfers.invalidateSession(forPeerDeviceID: peerDeviceID)
        cancelPinnedTextTransferRetry()
        peerCapabilityRegistry.clearEndedConnectionEvidence(forPeerDeviceID: peerDeviceID)
        currentSessionVerificationCandidateByPeerDeviceID.removeValue(forKey: peerDeviceID)
        bootstrapStateByPeerDeviceID.removeValue(forKey: peerDeviceID)
        inboundFormattingBaselineCoveredNoteIDsByPeerDeviceID[peerDeviceID] = nil
        inboundProtectedBootstrapNoteIDsByPeerDeviceID[peerDeviceID] = nil
        pendingReceivedBootstrapByPeerDeviceID.removeValue(forKey: peerDeviceID)
    }

    /// `connection` is the live connection the announcement arrived on, captured
    /// when the transport delivered it; nil for any other session.
    private func handleBootstrapCapabilityAnnouncement(
        _ announcement: SyncPeerBootstrapCapabilityAnnouncement,
        from peerID: MCPeerID,
        connection: SyncPeerConnectionLedger.Connection?
    ) async {
        guard announcement.version == SyncPeerBootstrapCapabilityAnnouncement.currentVersion else {
            return
        }
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        // A message from an earlier connection of the same device can be
        // processed after a reconnect; it describes the earlier process and
        // changes nothing.
        guard let connection, connectionLedger.isCurrent(connection, for: peerID),
              transport.hasConnectedPeer(peerID),
              peerCapabilityRegistry.recordCurrentConnectionAnnouncement(
                announcement, forPeerDeviceID: deviceID, connection: connection) else { return }
        if verificationCandidate != nil, let candidate = announcement.verificationCandidate {
            currentSessionVerificationCandidateByPeerDeviceID[deviceID] = (peerID, candidate, connection)
        }
        if await permitsPinnedTextTransfer(with: peerID),
           bootstrapStateByPeerDeviceID[deviceID]?.snapshot.pinnedTextSchemaVersion == nil {
            bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
            bootstrapStateByPeerDeviceID.removeValue(forKey: deviceID)
        }
        bootstrapCapabilityResolutionTasks.removeValue(forKey: deviceID)?.cancel()
        if (await transport.connectedPeers()).contains(peerID) {
            await beginBootstrap(to: peerID)
            await flushPinnedTextTransfers()
        }
    }

    private func startBootstrapCapabilityResolution(for peerID: MCPeerID) {
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        guard !peerCapabilityRegistry.isBootstrapCapabilityResolved(forPeerDeviceID: deviceID),
              bootstrapCapabilityResolutionTasks[deviceID] == nil else { return }
        bootstrapCapabilityResolutionTasks[deviceID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.resolveBootstrapCapabilityFallback(for: peerID)
        }
    }

    private func resolveBootstrapCapabilityFallback(for peerID: MCPeerID) async {
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        bootstrapCapabilityResolutionTasks.removeValue(forKey: deviceID)
        guard (await transport.connectedPeers()).contains(peerID),
              !peerCapabilityRegistry.isBootstrapCapabilityResolved(forPeerDeviceID: deviceID) else {
            return
        }
        peerCapabilityRegistry.recordBootstrapSessionFallbackUnsupported(
            forPeerDeviceID: deviceID
        )
        await flushUnsentBatches()
    }

    private func finishLegacyFlushAndSchedulePendingIfNeeded() {
        isFlushingLegacy = false
        let shouldFlushLegacyAgain = pendingLegacyFlushAfterActiveSend
        pendingLegacyFlushAfterActiveSend = false

        guard shouldFlushLegacyAgain else { return }
        if isOutboundSuspendedForRecovery {
            outboundFlushRequestedWhileRecoverySuspended = true
        } else {
            Task { [weak self] in
                await self?.requestLegacyFlush()
            }
        }
    }

    private static func pendingChangesFileURL() -> URL {
        let supportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return supportDirectory
            .appendingPathComponent("MyRAM", isDirectory: true)
            .appendingPathComponent("sync-pending-changes.json")
    }

    nonisolated private static func unsentBatchQueueFileURL() -> URL? {
        guard let supportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            return nil
        }

        return supportDirectory
            .appendingPathComponent("MyRAM", isDirectory: true)
            .appendingPathComponent("ios-unsent-batch-queue.json")
    }

    private func rememberTrustedPeer(_ peerID: MCPeerID) {
        let identity = MyRAMPeerIdentity(peerID: peerID)
        trustedPeerStore.trust(TrustedPeer(id: identity.deviceID, displayName: identity.displayName))
        trustedPeerStore.markSeen(peerID: identity.deviceID)
        updateAvailableTrustState()
    }

    private func updateAvailableTrustState() {
        availablePeers = availablePeers.map { peer in
            var updated = peer
            updated.isTrusted = trustedPeerStore.contains(peerID: peer.deviceID)
            return updated
        }
    }

    private func addOrUpdateAvailablePeer(_ peer: MyRAMDiscoveredPeer) {
        if let index = availablePeers.firstIndex(where: { $0.deviceID == peer.deviceID }) {
            availablePeers[index] = peer
        } else {
            availablePeers.append(peer)
        }
    }

    private func displayName(for peerID: MCPeerID) -> String {
        MyRAMPeerIdentity(peerID: peerID).displayName
    }

    private func description(for state: MCSessionState) -> String {
        switch state {
        case .notConnected:
            "Not connected"
        case .connecting:
            "Connecting"
        case .connected:
            "Connected"
        @unknown default:
            "Unknown"
        }
    }

    private func benchmarkLabel(for state: MCSessionState) -> String {
        switch state {
        case .notConnected:
            "notConnected"
        case .connecting:
            "connecting"
        case .connected:
            "connected"
        @unknown default:
            "unknown"
        }
    }
}

extension MyRAMSyncController: MyRAMSyncControlling {}

extension MyRAMSyncController: MyRAMSyncConvergenceStatusConfiguring {
    func registerRetainedIncomingAcknowledgementRoutes() {
        guard let retained = durableIncomingBatchesProvider?() else { return }
        for batch in retained where acknowledgementPeerByRemoteBatchID[batch.id] == nil {
            // Nearby batch senders queue their own operations. On recovery, use
            // the persisted origin only as a fallback for the lost live route.
            acknowledgementPeerByRemoteBatchID[batch.id] = batch.originDeviceID.uuidString
        }
    }
}

extension MyRAMSyncController: MyRAMSyncBootstrapConfiguring {}

extension MyRAMSyncController: PendingSyncQueueAdministrating {
    func suspendOutboundForRecovery() {
        recoveryRequested = true
        isOutboundSuspendedForRecovery = true
    }

    func resumeOutboundAfterRecovery() {
        let shouldFlush = outboundFlushRequestedWhileRecoverySuspended
        isOutboundSuspendedForRecovery = false
        recoveryRequested = false
        outboundFlushRequestedWhileRecoverySuspended = false
        if shouldFlush {
            flushAllOutboundWork()
        }
    }

    func legacyQueueSnapshot() async -> SyncQueueSnapshot {
        await waitForTargetMutations()
        return await syncEngine.queueSnapshot()
    }

    func legacyQueueHealth() async -> SyncQueuePersistenceHealth {
        await waitForTargetMutations()
        return await syncEngine.queuePersistenceHealth()
    }

    func replaceLegacyQueueSnapshot(_ snapshot: SyncQueueSnapshot) async throws {
        try runtimeConfiguration.requireApplicationSync()
        await waitForTargetMutations()
        try await syncEngine.replaceQueueSnapshot(snapshot)
        await updatePendingCount()
    }

    private func waitForTargetMutations() async {
        let tails = targetMutationTails.values.map(\.task)
        for tail in tails {
            await tail.value
        }
    }

    private func targetMutationKey(entityType: SyncEntityType, entityID: String) -> String {
        "\(entityType.rawValue):\(entityID.lowercased())"
    }

    func unsentBatchQueueSnapshot() -> FileBackedSyncBatchQueueSnapshot {
        unsentBatches.snapshot()
    }

    func replaceUnsentBatches(_ batches: [SyncBatch]) async throws {
        try runtimeConfiguration.requireApplicationSync()
        for batch in batches {
            try validateDurableAdmission(batch)
        }
        try unsentBatches.replacePendingBatches(batches)
        outstandingBatchDeliveries.reset()
        await updatePendingCount()
    }

    func refreshPendingSyncStatus() async {
        await updatePendingCount()
    }

#if DEBUG
    func injectUnsentBatchPersistenceFailureForNextWrite() {
        unsentBatches.injectPersistenceFailureForNextWrite()
    }
#endif
}

extension MyRAMSyncController: SyncConvergenceLocalBatchTransportAdapter {}

extension MyRAMSyncController: SyncConvergenceRemoteAcknowledgementRetaining {
    func retainCompletedRemoteBatchAcknowledgements(_ batchIDs: Set<SyncBatchID>) async {
        for batchID in batchIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let peerDeviceID = acknowledgementPeerByRemoteBatchID.removeValue(forKey: batchID) else {
                continue
            }
            await enqueueBatchAcknowledgement(
                batchID: batchID,
                peerDeviceID: peerDeviceID
            )
        }
    }
}

extension MyRAMSyncController: MCSessionDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        transportDiagnostics.record("session.callback", session: session, peer: peerID, detail: "state=\(state.rawValue)")
        // Record transport order before any actor hop can reorder delivery.
        connectionLedger.recordState(state, for: peerID)
        Task { @MainActor in
            recordReconnectState("session.actor.entered", peer: peerID, callbackSession: session, callbackState: state)
            defer {
                recordReconnectState("session.actor.completed", peer: peerID, callbackSession: session, callbackState: state)
            }
            guard session === self.session else {
                transportDiagnostics.record("session.staleCallbackIgnored", session: session, peer: peerID)
                return
            }
            let identity = MyRAMPeerIdentity(peerID: peerID)
            transportDiagnostics.record("session.state", session: session, peer: peerID, detail: "state=\(state.rawValue)")
            // Record the raw callback, but let only its concrete peer mutate invitation state.
            if state == .notConnected,
               let current = availablePeers.first(where: { $0.deviceID == identity.deviceID }),
               current.peerID != peerID {
                transportDiagnostics.record("session.retiredPeerCallback", session: session, peer: peerID)
                clearConnectingState(for: peerID, state: state)
                scheduleReconnectIfPossible(for: identity.deviceID)
                return
            }
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .peerConnectionState,
                peerDeviceID: identity.deviceID,
                outcome: benchmarkLabel(for: state)
            )
            connectedPeers = session.connectedPeers.map { MyRAMPeerIdentity(peerID: $0).displayName }
            lastConnectionEvent = "\(description(for: state)): \(displayName(for: peerID))"

            if state == .connected || state == .notConnected {
                clearConnectingState(for: peerID, state: state)
            }

            if state == .notConnected {
                if applicationSyncEnabled { handlePeerDisconnect(peerDeviceID: identity.deviceID) }
                scheduleReconnectIfPossible(for: identity.deviceID)
            }

            if state == .connected, !applicationSyncEnabled {
                cancelReconnectRetry(for: identity.deviceID)
                rememberTrustedPeer(peerID)
                return
            }

            if state == .connected {
                cancelReconnectRetry(for: identity.deviceID)
                rememberTrustedPeer(peerID)
                await flushBatchAcknowledgements(forPeerDeviceID: identity.deviceID)
                Task { await onFlushLocalConvergenceRequested?() }
                await sendBootstrapCapabilityAnnouncement(to: peerID)
                await beginBootstrap(to: peerID)
                startBootstrapCapabilityResolution(for: peerID)
                flushAllOutboundWork()
            }
        }
        transportDiagnostics.record("session.callback.enqueued", session: session, peer: peerID, detail: "state=\(state.rawValue)")
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        let receivedOn = connectionLedger.connection(for: peerID)
        Task { @MainActor in
            transportDiagnostics.record("application.received", session: session, peer: peerID, detail: "bytes=\(data.count)")
            guard applicationSyncEnabled else { return }
            guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                  message.schemaVersion == MultipeerSyncMessageEnvelope.currentSchemaVersion else {
                return
            }

            switch message.kind {
            case .legacySyncEnvelope:
                guard let envelope = try? JSONDecoder().decode(SyncEnvelope.self, from: message.payload) else { return }
                await receiveLegacyEnvelope(envelope, from: peerID)

            case .batchSync:
                guard let envelope = try? MultipeerSyncMessageCoding.decodeBatchPayload(
                    message.payload
                ) else { return }
                let identity = MyRAMPeerIdentity(peerID: peerID)
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchReceived,
                    batchID: String(describing: envelope.batch.id),
                    peerDeviceID: identity.deviceID,
                    itemCount: envelope.batch.changes.count
                )
                let admission = SyncBatchTransportAdmissionPlanner.inboundAdmission(
                    schemaVersion: envelope.schemaVersion,
                    activationEnabled: SyncBatchAnchoredPayloadCapability.isEnabled,
                    hasExplicitCurrentSessionV2Support:
                        peerCapabilityRegistry
                            .hasExplicitCurrentSessionV2Support(
                                forPeerDeviceID: identity.deviceID
                            ),
                    hasExplicitCurrentSessionStructuralMarkSupport:
                        peerCapabilityRegistry
                            .hasExplicitCurrentSessionStructuralMarkSupport(
                                forPeerDeviceID: identity.deviceID
                            )
                )
                guard admission == .admitV1
                        || admission == .admitV2
                        || admission == .admitV3 else {
                    MyRAMSyncBenchmarkTelemetry.shared.record(
                        .batchCaptureCompleted,
                        batchID: String(describing: envelope.batch.id),
                        peerDeviceID: identity.deviceID,
                        outcome: "rejectedByAdmission"
                    )
                    return
                }
                if admission == .admitV3 {
                    let coveredNoteIDs =
                        inboundFormattingBaselineCoveredNoteIDsByPeerDeviceID[
                            identity.deviceID
                        ] ?? []
                    guard envelope.batch.changes.count == 1,
                          case .noteStructuralMarksChanged(let marks) =
                            envelope.batch.changes[0],
                          coveredNoteIDs.contains(marks.noteID) else {
                        MyRAMSyncBenchmarkTelemetry.shared.record(
                            .batchCaptureCompleted,
                            batchID: String(describing: envelope.batch.id),
                            peerDeviceID: identity.deviceID,
                            outcome: "rejectedMissingInboundFormattingBaseline"
                        )
                        return
                    }
                }
                guard (try? SyncBatchAnchoredPayloadPolicy.validateInbound(envelope.batch)) != nil else {
                    MyRAMSyncBenchmarkTelemetry.shared.record(
                        .batchCaptureCompleted,
                        batchID: String(describing: envelope.batch.id),
                        peerDeviceID: identity.deviceID,
                        outcome: "rejectedByPayloadPolicy"
                    )
                    return
                }
                enqueueIncomingBatch(envelope.batch, from: peerID)
                return

            case .batchAcknowledgement:
                guard let acknowledgement = try? JSONDecoder().decode(SyncBatchAcknowledgement.self, from: message.payload) else { return }
                await handleBatchAcknowledgement(acknowledgement, from: peerID)
            case .pinnedTextTransfer:
                guard session === self.session, canUsePinnedTextTransfer,
                      let delivery = try? MultipeerSyncMessageCoding.decodePinnedTextTransferPayload(message.payload) else { return }
                await receivePinnedTextTransfer(delivery, from: peerID)
            case .pinnedTextTransferAcknowledgement:
                guard session === self.session,
                      let acknowledgement = try? JSONDecoder().decode(SyncConvergencePinnedTextTransferAcknowledgement.self, from: message.payload) else { return }
                await receivePinnedTextTransferAcknowledgement(acknowledgement, from: peerID)
            case .bootstrapCapability:
                guard let announcement = try? JSONDecoder().decode(
                    SyncPeerBootstrapCapabilityAnnouncement.self,
                    from: message.payload
                ) else { return }
                await handleBootstrapCapabilityAnnouncement(announcement, from: peerID,
                    connection: session === self.session ? receivedOn : nil)
            case .bootstrapSnapshot:
                guard let snapshot = try? MultipeerSyncMessageCoding.decodeLegacyBootstrapSnapshot(message.payload)
                else { return }
                await receiveBootstrapSnapshot(snapshot, from: peerID)
            case .protectedBootstrapSnapshot:
                guard session === self.session, await permitsPinnedTextTransfer(with: peerID),
                      let snapshot = try? MultipeerSyncMessageCoding.decodeProtectedBootstrapSnapshot(message.payload)
                else { return }
                await receiveBootstrapSnapshot(snapshot, from: peerID)
            case .protectedBootstrapAcknowledgement:
                guard session === self.session, await permitsPinnedTextTransfer(with: peerID),
                      let acknowledgement = try? JSONDecoder().decode(SyncPeerBootstrapAcknowledgement.self, from: message.payload)
                else { return }
                await handleBootstrapAcknowledgement(acknowledgement, from: peerID, protectedWire: true)
            case .bootstrapAcknowledgement:
                guard let acknowledgement = try? JSONDecoder().decode(
                    SyncPeerBootstrapAcknowledgement.self,
                    from: message.payload
                ) else { return }
                await handleBootstrapAcknowledgement(acknowledgement, from: peerID)
            }

            rememberTrustedPeer(peerID)
            lastConnectionEvent = "Received sync from \(displayName(for: peerID))"
            await updatePendingCount()
        }
    }

    private func permitsPinnedTextTransfer(with peerID: MCPeerID) async -> Bool {
        guard applicationSyncEnabled, canUsePinnedTextTransfer else { return false }
        let peers = await transport.connectedPeers()
        return permitsPinnedTextTransfer(with: peerID, connectedPeers: peers)
    }

    private func permitsPinnedTextTransfer(with peerID: MCPeerID, connectedPeers: [MCPeerID]) -> Bool {
        guard applicationSyncEnabled, canUsePinnedTextTransfer,
              connectedPeers == [peerID], transport.hasConnectedPeer(peerID) else { return false }
        return peerCapabilityRegistry.permitsPinnedTextTransfer(
            forPeerDeviceID: MyRAMPeerIdentity(peerID: peerID).deviceID,
            connectedPeerDeviceIDs: connectedPeers.map { MyRAMPeerIdentity(peerID: $0).deviceID },
            activationEnabled: canUsePinnedTextTransfer
        )
    }

    private func cancelPinnedTextTransferRetry() {
        pinnedTextTransferRetryTask?.cancel()
        pinnedTextTransferRetryTask = nil
        pinnedTextTransferRetryAttempt = 0
    }

    private func schedulePinnedTextTransferRetry() {
        guard pinnedTextTransferRetryTask == nil else { return }
        let delay = pinnedTextTransferRetryDelays[min(pinnedTextTransferRetryAttempt, pinnedTextTransferRetryDelays.count - 1)]
        pinnedTextTransferRetryAttempt = min(pinnedTextTransferRetryAttempt + 1, pinnedTextTransferRetryDelays.count - 1)
        pinnedTextTransferRetryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pinnedTextTransferRetryTask = nil
            await self.flushPinnedTextTransfers()
        }
    }

    private func flushPinnedTextTransfers() async {
        guard canUsePinnedTextTransfer, applicationSyncEnabled, !isFlushingPinnedTextTransfers,
              let owner = pinnedTextOutboundOwner else { return }
        if isOutboundSuspendedForRecovery || recoveryRequested {
            outboundFlushRequestedWhileRecoverySuspended = true
            return
        }
        if checkedPublicationLeaseCount > 0 {
            schedulePinnedTextTransferRetry()
            return
        }
        isFlushingPinnedTextTransfers = true
        defer { isFlushingPinnedTextTransfers = false }
        let peers = await transport.connectedPeers()
        guard peers.count == 1, let peer = peers.first, permitsPinnedTextTransfer(with: peer, connectedPeers: peers),
              !isOutboundSuspendedForRecovery, !recoveryRequested else {
            cancelPinnedTextTransferRetry()
            return
        }
        let deviceID = MyRAMPeerIdentity(peerID: peer).deviceID
        do {
            let notes = try owner.pendingTransferNoteIDs()
            guard !notes.isEmpty else { cancelPinnedTextTransferRetry(); return }
            // An existing peer may still need an ordinary pin that belongs to
            // the frozen pre-transfer projection before its snapshot can match.
            await requestLegacyFlush()
            guard await permitsPinnedTextTransfer(with: peer), !isOutboundSuspendedForRecovery,
                  !recoveryRequested, checkedPublicationLeaseCount == 0,
                  pinnedTextOutboundOwner === owner else { return }
            // An already connected peer may have bootstrapped before the first
            // transfer was captured. That snapshot cannot authorize incorporation.
            // Freeze the newly committed oldest-pending preimage before sending.
            if !notes.isSubset(of: bootstrapStateByPeerDeviceID[deviceID]?.snapshot.pendingTransferBaselineNoteIDs ?? []) {
                bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
                bootstrapStateByPeerDeviceID.removeValue(forKey: deviceID)
                await beginBootstrap(to: peer)
            }
            for noteID in notes.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard await permitsPinnedTextTransfer(with: peer), !isOutboundSuspendedForRecovery,
                      !recoveryRequested, checkedPublicationLeaseCount == 0,
                      pinnedTextOutboundOwner === owner else { break }
                // The receiver may replay a durable receipt before bootstrap,
                // but cannot incorporate a new group without protected coverage.
                guard let delivery = try owner.prepareTransferDelivery(noteID: noteID) else { continue }
                let reservation = outstandingPinnedTextTransfers.reserve(delivery.id, forPeerDeviceID: deviceID)
                do {
                    try await sendTransportData(MultipeerSyncMessageCoding.encodePinnedTextTransfer(delivery),
                                                toPeers: [peer], mode: .reliable)
                } catch {
                    if let reservation { outstandingPinnedTextTransfers.release(reservation) }
                    lastErrorMessage = "Unable to deliver the complete pinned text transfer."
                }
            }
            // A matching whole-group ACK alone may retire the durable entry.
            // Read the journal again after the suspending send(s).
            if try owner.pendingTransferNoteIDs().isEmpty { cancelPinnedTextTransferRetry() }
            else if await permitsPinnedTextTransfer(with: peer) { schedulePinnedTextTransferRetry() }
        } catch {
            lastErrorMessage = "Unable to prepare pending pinned text transfers."
            if await permitsPinnedTextTransfer(with: peer) { schedulePinnedTextTransferRetry() }
        }
        await updatePendingCount()
    }

    private func receivePinnedTextTransferAcknowledgement(_ acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement,
                                                          from peerID: MCPeerID) async {
        guard await permitsPinnedTextTransfer(with: peerID), !isOutboundSuspendedForRecovery,
              !recoveryRequested, let owner = pinnedTextOutboundOwner else { return }
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        guard outstandingPinnedTextTransfers.isAwaitingAcknowledgement(acknowledgement.transferID,
                                                                         forPeerDeviceID: deviceID) else { return }
        _ = await completePinnedTextTransfer(acknowledgement, from: peerID, owner: owner, requiresOutstanding: true)
    }

    /// The peer's protected snapshot can prove it already holds a pending
    /// transfer; complete it exactly as its acknowledgement would.
    private func completePinnedTextTransfersRepresented(in snapshot: SyncPeerBootstrapSnapshot,
                                                        from peerID: MCPeerID) async {
        guard snapshot.pinnedTextSchemaVersion != nil, await permitsPinnedTextTransfer(with: peerID),
              !isOutboundSuspendedForRecovery, !recoveryRequested, let owner = pinnedTextOutboundOwner else { return }
        do {
            while let delivery = try owner.representedPendingTransferDelivery(in: snapshot) {
                guard await completePinnedTextTransfer(.init(delivery: delivery), from: peerID, owner: owner,
                                                       requiresOutstanding: false) else { return }
            }
        } catch {
            lastErrorMessage = "Unable to record the complete pinned text transfer acknowledgement."
            schedulePinnedTextTransferRetry()
        }
    }

    private func completePinnedTextTransfer(_ acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement,
                                            from peerID: MCPeerID, owner: MacLegacyOutboundOwner,
                                            requiresOutstanding: Bool) async -> Bool {
        let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
        do {
            let queue = await syncEngine.queueSnapshot()
            guard let superseded = try owner.supersededLegacyMarkerIDs(in: queue.pendingChanges,
                by: acknowledgement) else { return false }
            // Retire represented predecessor history before removing the only
            // durable replay preimage. Interruption retains the complete group.
            try await retireCoveredLegacyChanges(superseded)
            guard await permitsPinnedTextTransfer(with: peerID),
                  !isOutboundSuspendedForRecovery, !recoveryRequested,
                  pinnedTextOutboundOwner === owner,
                  !requiresOutstanding || outstandingPinnedTextTransfers.isAwaitingAcknowledgement(
                    acknowledgement.transferID, forPeerDeviceID: deviceID),
                  try owner.acknowledgeTransfer(acknowledgement) else { return false }
            outstandingPinnedTextTransfers.release(acknowledgement.transferID)
            cancelPinnedTextTransferRetry()
            // The next group or ordinary history requires a new baseline.
            bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
            bootstrapStateByPeerDeviceID.removeValue(forKey: deviceID)
            lastErrorMessage = nil
            await updatePendingCount()
            await beginBootstrap(to: peerID)
            await flushUnsentBatches()
            await requestLegacyFlush()
            return true
        } catch {
            lastErrorMessage = "Unable to record the complete pinned text transfer acknowledgement."
            schedulePinnedTextTransferRetry()
            return false
        }
    }

    private func receivePinnedTextTransfer(_ delivery: SyncConvergencePinnedTextTransferDelivery,
                                           from peerID: MCPeerID) async {
        guard await permitsPinnedTextTransfer(with: peerID),
              UUID(uuidString: MyRAMPeerIdentity(peerID: peerID).deviceID) == delivery.originDeviceID,
              let onPinnedTextTransferReceived else { return }
        do {
            let deviceID = MyRAMPeerIdentity(peerID: peerID).deviceID
            let covered = inboundProtectedBootstrapNoteIDsByPeerDeviceID[deviceID]?.contains(delivery.transfer.noteID) == true
            guard let acknowledgement = try await onPinnedTextTransferReceived(delivery, covered),
                  acknowledgement.matches(delivery),
                  await permitsPinnedTextTransfer(with: peerID) else { return }
            try await sendTransportData(MultipeerSyncMessageCoding.encodePinnedTextTransferAcknowledgement(acknowledgement),
                                        toPeers: [peerID], mode: .reliable)
        } catch {
            lastErrorMessage = "Unable to incorporate or confirm the complete pinned text transfer."
        }
    }

    private func receiveLegacyEnvelope(_ envelope: SyncEnvelope, from peerID: MCPeerID) async {
        let preparation = await syncEngine.prepareIncomingEnvelope(envelope)
        if !preparation.acknowledgedLocalChanges.isEmpty {
            await onLocalChangesAcknowledged?(preparation.acknowledgedLocalChanges)
        }

        let candidateChanges = preparation.candidateChanges
        let callbackResults = await onChangesReceived?(candidateChanges) ?? []
        let dispositions = Self.validatedDispositions(
            callbackResults,
            candidateChanges: candidateChanges
        )
        let appliedIDs = Set(dispositions.compactMap { element in
            element.value == .applied ? element.key : nil
        })
        do {
            try await syncEngine.commitHandledIncomingChanges(appliedIDs)
        } catch {
            lastErrorMessage = "Unable to confirm nearby sync."
            await updatePendingCount()
            return
        }
        await sendAcknowledgement(
            forChangeIDs: appliedIDs.union(preparation.alreadyHandledChangeIDs),
            to: peerID
        )
        lastSyncAt = envelope.sentAt
        await updatePendingCount()
        if !isOutboundSuspendedForRecovery,
           !(await transport.connectedPeers()).isEmpty,
           await syncEngine.pendingChangeCount() > 0 {
            await requestLegacyFlush()
        }
    }

    private static func validatedDispositions(
        _ results: [LegacyIncomingChangeResult],
        candidateChanges: [SyncChange]
    ) -> [UUID: LegacyIncomingCandidateDisposition] {
        let candidateIDs = Set(candidateChanges.map(\.id))
        var dispositions = Dictionary(
            uniqueKeysWithValues: candidateIDs.map { ($0, LegacyIncomingCandidateDisposition.retryRequired) }
        )
        var seenResultIDs: Set<UUID> = []
        for result in results {
            guard candidateIDs.contains(result.changeID),
                  seenResultIDs.insert(result.changeID).inserted else {
                continue
            }
            dispositions[result.changeID] = result.disposition
        }
        return dispositions
    }

    nonisolated func session(
        _ session: MCSession,
        didReceive stream: InputStream,
        withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {}

    nonisolated func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {}

    nonisolated func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {}
}

extension MyRAMSyncController: MCNearbyServiceAdvertiserDelegate {
    nonisolated func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        transportDiagnostics.record("invitation.incoming.callback", peer: peerID, owner: advertiser, context: context)
        Task { @MainActor in
            // An updated Mac is a responder. An incoming Mac invitation
            // would race the iPhone-owned connection and is not admitted.
            if invitationRoleByPeerID[peerID] == .macResponder {
                transportDiagnostics.record("invitation.ios.reverseRejected", session: session, peer: peerID)
                invitationHandler(false, nil)
                return
            }
            lastConnectionEvent = "Invitation from \(displayName(for: peerID))"
            rememberTrustedPeer(peerID)
            transportDiagnostics.record("invitation.incoming.accepted", session: session, peer: peerID, owner: advertiser, context: context)
            invitationHandler(true, session)
        }
    }

    nonisolated func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didNotStartAdvertisingPeer error: Error
    ) {
        Task { @MainActor in
            lastConnectionEvent = "Advertising failed"
            lastErrorMessage = error.localizedDescription
        }
    }
}

extension MyRAMSyncController: MCNearbyServiceBrowserDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        transportDiagnostics.record("discovery.callback", peer: peerID, owner: browser)
        Task { @MainActor in
            let identity = MyRAMPeerIdentity(peerID: peerID)
            let discoveredPeer = MyRAMDiscoveredPeer(
                peerID: peerID,
                deviceID: identity.deviceID,
                displayName: identity.displayName,
                isTrusted: trustedPeerStore.contains(peerID: identity.deviceID)
            )
            // Publish discovery before suspension. An older callback must not overwrite
            // a newer peer incarnation when its transport lookup resumes.
            if let existing = availablePeers.first(where: { $0.deviceID == identity.deviceID }),
               existing.peerID != peerID {
                invitationRoleByPeerID.removeValue(forKey: existing.peerID)
            }
            addOrUpdateAvailablePeer(discoveredPeer)
            // A discovered Mac responder remains a responder for this exact
            // incarnation. Missing, malformed or conflicting later hints cannot
            // allow a competing reverse invitation. A newly discovered role
            // may upgrade to responder, but discovery never grants trust.
            if let role = SyncBatchPeerCapabilityCodec.invitationRole(from: info),
               invitationRoleByPeerID[peerID] != .macResponder {
                invitationRoleByPeerID[peerID] = role
            }
            if peerCapabilityRegistry.isBootstrapCapabilityResolved(
                forPeerDeviceID: identity.deviceID
            ) {
                bootstrapCapabilityResolutionTasks.removeValue(forKey: identity.deviceID)?.cancel()
            }
            transportDiagnostics.record("discovery.found", session: session, peer: peerID)
            let peers = await transport.connectedPeers()
            guard availablePeers.contains(where: { $0.deviceID == identity.deviceID && $0.peerID == peerID }) else { return }
            if applicationSyncEnabled, peers.contains(peerID) {
                if peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                    forPeerDeviceID: identity.deviceID
                ) {
                    await beginBootstrap(to: peerID)
                } else {
                    await flushUnsentBatches()
                }
            }
            lastConnectionEvent = "Found \(identity.displayName)"

            if discoveredPeer.isTrusted,
               availablePeers.contains(where: { $0.deviceID == identity.deviceID && $0.peerID == peerID }) {
                invite(discoveredPeer, origin: .discovery)
            }
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor in
            let identity = MyRAMPeerIdentity(peerID: peerID)
            guard availablePeers.contains(where: { $0.deviceID == identity.deviceID && $0.peerID == peerID }) else { return }
            lastConnectionEvent = "Lost \(identity.displayName)"
            invitationRoleByPeerID.removeValue(forKey: peerID)
            // Discovery loss cancels a queued retry but never resets the
            // invitation's terminality or replenishes its retry budget.
            availablePeers.removeAll { $0.peerID == peerID }
            // Discovery loss is not the terminal session callback for an invitation.
            cancelReconnectRetry(for: identity.deviceID)
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        Task { @MainActor in
            lastConnectionEvent = "Browsing failed"
            lastErrorMessage = error.localizedDescription
        }
    }
}
