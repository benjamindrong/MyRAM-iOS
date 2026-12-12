#if os(macOS)
import Foundation
import CryptoKit
@preconcurrency import MultipeerConnectivity
import NearbySyncCore
import SwiftData

struct MacSyncDiscoveredPeer: Identifiable, Equatable {
    let peerID: MCPeerID
    let deviceID: String
    let displayName: String

    var id: String { deviceID }
}

@MainActor
final class MacSyncBatchController: NSObject, ObservableObject, SyncConvergenceLocalBatchTransportAdapter {
    private struct IncomingBatchWork {
        let batch: SyncBatch
        let peerID: MCPeerID
    }

    private struct PendingReceivedBootstrap {
        let snapshot: SyncPeerBootstrapSnapshot
        let peerID: MCPeerID
    }

    @Published private(set) var availablePeers: [MacSyncDiscoveredPeer] = []
    @Published private(set) var connectedPeers: [String] = []
    @Published private(set) var lastConnectionEvent = "Browsing for nearby MyRAM devices"
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var quarantinedWork: SyncConvergenceQuarantinedWork?
    @Published private(set) var pinnedTextRevision: UInt64 = 0
    @Published private(set) var legacyDeliveryError: String?
    @Published private(set) var authorizedCapturePeer: MacSyncDiscoveredPeer?

    weak var convergenceCoordinator: MacSyncConvergenceCoordinator?
#if DEBUG
    var onBootstrapOwnershipPreflightCompletedForTesting: (() async -> Void)?
    var onBootstrapCandidateCapturedForTesting: (() async -> Void)?
#endif

    private let runtimeConfiguration: MyRAMSyncRuntimeConfiguration
    private let exclusivePeerCaptureMode: Bool
    private let verificationCandidate: String?
    var requiresExclusivePeerAuthorization: Bool { exclusivePeerCaptureMode }
    nonisolated private let transportDiagnostics: MyRAMSyncTransportDiagnostics
    nonisolated private let connectionLedger: SyncPeerConnectionLedger
    var applicationSyncEnabled: Bool { runtimeConfiguration.applicationSyncEnabled }

    private let serviceType = "myram-sync"
    private let peerID: MCPeerID
    private let session: MCSession
    /// Keeps batch transport observable in tests without making capability policy configurable.
    private let connectedPeersProvider: () -> [MCPeerID]
    private let sendBatchDataOperation:
        (Data, [MCPeerID], MCSessionSendDataMode) throws -> Void
    /// Narrow test seam for observing outgoing invitation context.
    private let invitePeerOperation: (MCPeerID, Data, TimeInterval) -> Void
    private let advertiser: MCNearbyServiceAdvertiser
    private let browser: MCNearbyServiceBrowser
    private let accumulator: MacSyncBatchAccumulator
    private let context: ModelContext
    let conflictStore: SyncConflictStore
    private var readyBatchTask: Task<Void, Never>?
    private let unsentBatches: FileBackedSyncBatchQueue
    private var acknowledgementOutbox = SyncBatchAcknowledgementOutbox()
    private var outstandingBatchDeliveries = SyncBatchOutstandingDeliveryTracker()
    private var outstandingPinnedTextTransfers = SyncBatchOutstandingDeliveryTracker()
    private var pinnedTextTransferActivationEnabled: Bool {
        SyncPinnedTextTransferTransportCapability.isEnabled
    }
    // The durable batch remains authoritative until an application ACK, even
    // when MCSession.send succeeds but the peer does not acknowledge delivery.
    private var batchAckRetryTasks: [SyncBatchID: Task<Void, Never>] = [:]
    private var batchAckRetryAttempts: [SyncBatchID: Int] = [:]
    private var batchAckRetryDelays: [UInt64] = [
        3_000_000_000, 6_000_000_000, 12_000_000_000, 24_000_000_000, 30_000_000_000
    ]
    private var pendingBatchReceives = SyncBatchPendingReceiveTracker()
    private var acknowledgementPeerByRemoteBatchID: [SyncBatchID: String] = [:]
    private let legacyReceiver: MacLegacySyncReceiver
    private let legacyOutboundOwner: MacLegacyOutboundOwner
    private let legacyDeviceID: String
    private var legacyRetryTask: Task<Void, Never>?
    private var legacyRetryAttempt = 0
    private let legacyRetryDelays: [UInt64] = [
        3_000_000_000, 6_000_000_000, 12_000_000_000, 24_000_000_000, 30_000_000_000
    ]
    private let startAdvertisingOperation: () -> Void
    private let startBrowsingOperation: () -> Void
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
    private var localCaptureGeneration: UInt64 = 0
    private enum NetworkingLifecycle { case idle, running, stopped }
    private var networkingLifecycle = NetworkingLifecycle.idle
    private let stopAdvertisingOperation: () -> Void
    private let stopBrowsingOperation: () -> Void
    private let disconnectSessionOperation: () -> Void
    private struct PendingReplacementInvitation {
        let peerID: MCPeerID
        let context: Data?
        let retiringPeerID: MCPeerID
        let handler: (Bool, MCSession?) -> Void
    }
    // One invitation owns admission for each logical peer. A replacement cannot
    // enter the session while the preceding connection still owns membership.
    private var pendingReplacementInvitations: [String: PendingReplacementInvitation] = [:]
    // Routing hints are scoped to the exact discovered MPC incarnation, never a claimed ID.
    private var invitationRoleByPeerID: [MCPeerID: SyncBatchInvitationRole] = [:]
    private var pendingOutgoingInvitationByDeviceID: [String: MCPeerID] = [:]
    private var pendingIncomingInvitationByDeviceID: [String: MCPeerID] = [:]
    private var pendingIncomingBatchWork: [IncomingBatchWork] = []
    private var isProcessingIncomingBatchWork = false
    private var pendingReceivedBootstrapByPeerDeviceID: [String: PendingReceivedBootstrap] = [:]

    init(
        context: ModelContext,
        conflictStore: SyncConflictStore,
        unsentBatchQueueFileURL: URL? = MacSyncBatchController.unsentBatchQueueFileURL(),
        unsentBatchQueue: FileBackedSyncBatchQueue? = nil,
        startsNetworking: Bool = true,
        exclusivePeerCaptureMode: Bool =
            ProcessInfo.processInfo.arguments.contains("--myram-exclusive-peer-capture"),
        configurationBundle: Bundle = .main,
        identityProvider: () -> MacSyncDeviceIdentity = {
            MacSyncDeviceIdentityProvider().currentIdentity()
        },
        legacyReceiver: MacLegacySyncReceiver? = nil,
        startAdvertisingOperation: (() -> Void)? = nil,
        startBrowsingOperation: (() -> Void)? = nil,
        stopAdvertisingOperation: (() -> Void)? = nil,
        stopBrowsingOperation: (() -> Void)? = nil,
        disconnectSessionOperation: (() -> Void)? = nil,
        connectedPeersProvider: (() -> [MCPeerID])? = nil,
        sendBatchDataOperation:
            ((Data, [MCPeerID], MCSessionSendDataMode) throws -> Void)? = nil,
        invitePeerOperation:
            ((MCPeerID, Data, TimeInterval) -> Void)? = nil
    ) {
        let configuration = MyRAMSyncRuntimeConfiguration.current(bundle: configurationBundle)
        // Only validated Verification identities may bind the isolated MPC service.
        let effectiveServiceType = configuration.verificationServiceType ?? serviceType
        runtimeConfiguration = configuration
        verificationCandidate = configuration.testHostCandidate(bundle: configurationBundle)
        self.exclusivePeerCaptureMode = exclusivePeerCaptureMode
        transportDiagnostics = MyRAMSyncTransportDiagnostics(configuration: configuration)
        let identity = identityProvider()
        let retainedPeerID = MyRAMSyncDeviceIdentityStore.currentPeerID(displayName: identity.peerDisplayName)
        let retainedSession = MCSession(
            peer: retainedPeerID,
            securityIdentity: nil,
            encryptionPreference: .required
        )
        let retainedAdvertiser = MCNearbyServiceAdvertiser(
            peer: retainedPeerID,
            discoveryInfo: SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .macResponder),
            serviceType: effectiveServiceType
        )
        let retainedBrowser = MCNearbyServiceBrowser(
            peer: retainedPeerID,
            serviceType: effectiveServiceType
        )
        peerID = retainedPeerID
        session = retainedSession
        self.connectedPeersProvider =
            connectedPeersProvider ?? {
                retainedSession.connectedPeers
            }
        self.sendBatchDataOperation =
            sendBatchDataOperation ?? { data, peers, mode in
                try retainedSession.send(data, toPeers: peers, with: mode)
            }
        self.invitePeerOperation =
            invitePeerOperation ?? { peerID, context, timeout in
                retainedBrowser.invitePeer(
                    peerID,
                    to: retainedSession,
                    withContext: context,
                    timeout: timeout
                )
            }
        advertiser = retainedAdvertiser
        browser = retainedBrowser
        accumulator = MacSyncBatchAccumulator(originDeviceID: identity.id)
        self.context = context
        self.conflictStore = conflictStore
        legacyDeviceID = identity.id.uuidString
        legacyOutboundOwner = MacLegacyOutboundOwner(
            context: context, conflictStore: conflictStore, deviceID: identity.id.uuidString
        )
        unsentBatches = unsentBatchQueue ?? FileBackedSyncBatchQueue(fileURL: unsentBatchQueueFileURL)
        self.legacyReceiver = legacyReceiver ?? MacLegacySyncReceiver(
            context: context,
            conflictStore: conflictStore
        )
        self.startAdvertisingOperation = startAdvertisingOperation
            ?? { [retainedAdvertiser] in retainedAdvertiser.startAdvertisingPeer() }
        self.startBrowsingOperation = startBrowsingOperation
            ?? { [retainedBrowser] in retainedBrowser.startBrowsingForPeers() }

        self.stopAdvertisingOperation = stopAdvertisingOperation
            ?? { retainedAdvertiser.stopAdvertisingPeer() }
        self.stopBrowsingOperation = stopBrowsingOperation
            ?? { retainedBrowser.stopBrowsingForPeers() }
        self.disconnectSessionOperation = disconnectSessionOperation
            ?? { retainedSession.disconnect() }
        let connectionLedger = SyncPeerConnectionLedger()
        self.connectionLedger = connectionLedger
        peerCapabilityRegistry = SyncBatchPeerCapabilityRegistry(connectionLedger: connectionLedger)

        super.init()
        transportDiagnostics.record("owner.created", session: session, peer: retainedPeerID, detail: "advertiser=\(ObjectIdentifier(advertiser))", owner: browser)

        session.delegate = self
        advertiser.delegate = self
        browser.delegate = self
        if startsNetworking {
            startNetworkingIfNeeded()
        }

        guard applicationSyncEnabled else { return }
        readyBatchTask = Task { [weak self, accumulator] in
            let stream = await accumulator.readyLocalObligations()
            for await result in stream {
                switch result {
                case .success(let collection):
                    await self?.handlePreparedLocalObligations(collection)
                case .failure:
                    self?.lastErrorMessage = Self.capturePreparationFailureMessage
                }
            }
        }
    }

    deinit {
        readyBatchTask?.cancel()
        legacyRetryTask?.cancel()
        batchAckRetryTasks.values.forEach { $0.cancel() }
        bootstrapRetryTasks.values.forEach { $0.cancel() }
        bootstrapCapabilityResolutionTasks.values.forEach { $0.cancel() }
        if networkingLifecycle != .stopped {
            stopAdvertisingOperation()
            stopBrowsingOperation()
            disconnectSessionOperation()
        }
    }

    var connectionSummary: String {
        connectedPeers.isEmpty ? "Disconnected" : connectedPeers.joined(separator: ", ")
    }

    var hasConnectedPeers: Bool {
        networkingLifecycle != .stopped && !connectedPeersProvider().isEmpty
            && (!exclusivePeerCaptureMode || exclusiveCaptureSessionIsReady)
    }

    private func permitsCapturePeer(_ peer: MCPeerID) -> Bool {
        !exclusivePeerCaptureMode || authorizedCapturePeer?.peerID == peer
    }

    func requiresIPhoneInitiation(_ peer: MacSyncDiscoveredPeer) -> Bool {
        availablePeers.contains { $0.deviceID == peer.deviceID && $0.peerID == peer.peerID }
            && invitationRoleByPeerID[peer.peerID] == .iosInitiator
    }

#if DEBUG
    var retainedSessionForInvitationTests: MCSession { session }
#endif

    private var exclusiveCaptureSessionIsReady: Bool {
        guard exclusivePeerCaptureMode else { return true }
        let connected = connectedPeersProvider()
        return connected.count == 1 && connected.first == authorizedCapturePeer?.peerID
    }

    /// One explicit operator selection per launch, bound to the discovered MPC identity.
    /// A different peer can only be selected after terminating this process.
    @discardableResult
    func authorizeExclusivePeerForCapture(_ peer: MacSyncDiscoveredPeer) -> Bool {
        guard exclusivePeerCaptureMode,
              authorizedCapturePeer == nil,
              networkingLifecycle != .stopped,
              connectedPeersProvider().isEmpty,
              UUID(uuidString: peer.deviceID) != nil,
              peer.deviceID == MacSyncPeerIdentity(peerID: peer.peerID).deviceID,
              availablePeers.contains(where: {
                  $0.peerID == peer.peerID && $0.deviceID == peer.deviceID
              }) else {
            return false
        }
        authorizedCapturePeer = peer
        if requiresIPhoneInitiation(peer) {
            lastConnectionEvent = "Authorized \(peer.displayName); pair from iPhone"
            transportDiagnostics.record("invitation.mac.waitingForIPhone", session: session, peer: peer.peerID)
        } else {
            invite(peer)
        }
        return true
    }

    /// Captures current in-memory state only. No drain, invite, retry, queue
    /// writes, identities, note content, or transport mutations are performed.
    /// A new process cannot reconstruct the previous process's transient state.
    var readOnlySyncDiagnostics: String {
        let authorizedPeerHash = authorizedCapturePeer.map {
            Self.diagnosticHash($0.peerID.displayName)
        } ?? "none"
        var lines = [
            "schema=myram.mac.sync-diagnostics.v1",
            "networking=\(networkingLifecycle)",
            "mc_session_connected_count=\(session.connectedPeers.count)",
            "published_connected_count=\(connectedPeers.count)",
            "exclusive_capture_mode=\(exclusivePeerCaptureMode)",
            "exclusive_peer_authorized=\(authorizedCapturePeer != nil)",
            "exclusive_session_ready=\(exclusiveCaptureSessionIsReady)",
            "exclusive_authorized_peer_hash=\(authorizedPeerHash)",
            "pending_incoming_count=\(convergenceCoordinator?.pendingIncomingBatchCount ?? -1)",
            "pending_local_obligation_count=\(convergenceCoordinator?.pendingLocalObligationCount ?? -1)",
            "unsent_count=\(unsentBatches.pendingCount)",
            "legacy_pending_count=\((try? legacyOutboundOwner.pendingCount()) ?? -1)",
            "legacy_delivery_failed=\(legacyDeliveryError != nil)",
            "pending_incoming_transport_count=\(pendingIncomingBatchWork.count)",
            "processing_incoming=\(isProcessingIncomingBatchWork)"
        ]

        let peerIDs = Set(
            session.connectedPeers.map { MacSyncPeerIdentity(peerID: $0).deviceID }
        )
        lines.append("mc_session_peer_hashes=\(peerIDs.map(Self.diagnosticHash).sorted().joined(separator: ","))")

        for (index, item) in (quarantinedWork?.items ?? []).enumerated() {
            let domain: String
            switch item.domain {
            case .incoming: domain = "incoming"
            case .localObligation: domain = "localObligation"
            case .postCommit: domain = "postCommit"
            }
            let reason: String
            switch item.reason {
            case .localEvidenceContinuityViolation: reason = "localEvidenceContinuityViolation"
            case .localEvidenceIndexMismatch: reason = "localEvidenceIndexMismatch"
            case .localEvidenceInvalidOperation: reason = "localEvidenceInvalidOperation"
            case .localEvidenceBaseHashMismatch: reason = "localEvidenceBaseHashMismatch"
            case .staleAuthoritativeState: reason = "staleAuthoritativeState"
            case .anchoredTerminalStructuralFailure(let failure):
                reason = "anchoredTerminalStructuralFailure.\(failure.code.rawValue)"
            case .anchoredBootstrapConflict(let conflict):
                reason = "anchoredBootstrapConflict.\(conflict.reason.rawValue)"
            }
            lines.append(
                "quarantine[\(index)]=domain:\(domain),reason:\(reason)," +
                "batch:\(Self.diagnosticHash(item.batchID.uuidString))," +
                "origin:\(Self.diagnosticHash(item.originDeviceID.uuidString))," +
                "affected_notes:\(item.affectedNoteIDs.count)"
            )
        }
        lines.append("quarantine_count=\(quarantinedWork?.items.count ?? 0)")

        for (index, batch) in unsentBatches.pendingBatches.enumerated() {
            lines.append(
                "unsent[\(index)]=batch:\(Self.diagnosticHash(batch.id.uuidString))," +
                "origin:\(Self.diagnosticHash(batch.originDeviceID.uuidString))"
            )
        }
        let ackOwners = acknowledgementOutbox.pendingOwnersForDiagnostics
            .map {
                "batch:\(Self.diagnosticHash($0.batchID.uuidString))," +
                "peer:\(Self.diagnosticHash($0.peerDeviceID))"
            }.sorted()
        lines.append("ack_outbox_count=\(ackOwners.count)")
        lines += ackOwners.enumerated().map { "ack_outbox[\($0.offset)]=\($0.element)" }

        let deliveryOwners = outstandingBatchDeliveries.pendingOwnersForDiagnostics
            .map {
                "batch:\(Self.diagnosticHash($0.batchID.uuidString))," +
                "peer:\(Self.diagnosticHash($0.peerDeviceID))"
            }.sorted()
        lines.append("awaiting_delivery_ack_count=\(deliveryOwners.count)")
        lines += deliveryOwners.enumerated().map { "delivery[\($0.offset)]=\($0.element)" }

        let pendingReceive = pendingBatchReceives.pendingBatchIDsForDiagnostics
            .map { Self.diagnosticHash($0.uuidString) }.sorted()
        lines.append("receiving_batch_count=\(pendingReceive.count)")
        lines.append("receiving_batch_hashes=\(pendingReceive.joined(separator: ","))")

        let remoteACKOwners = acknowledgementPeerByRemoteBatchID.map {
            "batch:\(Self.diagnosticHash($0.key.uuidString))," +
            "peer:\(Self.diagnosticHash($0.value))"
        }.sorted()
        lines.append("remote_ack_route_count=\(remoteACKOwners.count)")
        lines += remoteACKOwners.enumerated().map { "remote_ack[\($0.offset)]=\($0.element)" }

        let knownPeers = peerIDs.union(bootstrapStateByPeerDeviceID.keys)
            .union(bootstrapPreparationPeerDeviceIDs)
            .union(pendingReceivedBootstrapByPeerDeviceID.keys)
            .union(acknowledgementPeerByRemoteBatchID.values)
        for (index, deviceID) in knownPeers.sorted().enumerated() {
            let bootstrap = bootstrapStateByPeerDeviceID[deviceID]
            lines.append(
                "peer[\(index)]=id:\(Self.diagnosticHash(deviceID))," +
                "capability_resolved:\(peerCapabilityRegistry.isBootstrapCapabilityResolved(forPeerDeviceID: deviceID))," +
                "current_session_v2:\(peerCapabilityRegistry.hasExplicitCurrentSessionV2Support(forPeerDeviceID: deviceID))," +
                "bootstrap_preparing:\(bootstrapPreparationPeerDeviceIDs.contains(deviceID))," +
                "bootstrap_pending:\(bootstrap != nil)," +
                "bootstrap_ready:\(bootstrap?.ordinarySyncReady == true)," +
                "baseline_ack:\(bootstrap?.hasSequenceBaselineAcknowledgement == true)," +
                "bootstrap_retry:\(bootstrap?.retryAttempt ?? -1)," +
                "withheld_historical_batches:\(bootstrap?.withheldHistoricalBatchIDs.count ?? 0)," +
                "frozen_unsent_batches:\(bootstrap?.frozenUnsentBatchIDs.count ?? 0)," +
                "frozen_local_batches:\(bootstrap?.frozenLocalObligationBatchIDs.count ?? 0)"
            )
            guard let bootstrap else { continue }
            let expectedNoteIDs = Set(bootstrap.snapshot.notes.map(\.id))
            let missingNoteIDs = expectedNoteIDs.subtracting(
                bootstrap.sequenceBaselineCoveredNoteIDs
            )
            let missingHashes = missingNoteIDs.map { Self.diagnosticHash($0.uuidString) }
                .sorted().joined(separator: ",")
            let coverageState: String
            if !bootstrap.hasSequenceBaselineAcknowledgement {
                coverageState = "awaiting_acknowledgement"
            } else if !missingNoteIDs.isEmpty {
                coverageState = "partial_note_baseline"
            } else if !bootstrap.ordinarySyncReady {
                coverageState = "post_baseline_incomplete"
            } else {
                coverageState = "complete"
            }
            lines.append(
                "peer[\(index)]_bootstrap_coverage=state:\(coverageState)," +
                "expected_notes:\(expectedNoteIDs.count)," +
                "acknowledged_notes:\(bootstrap.sequenceBaselineCoveredNoteIDs.count)," +
                "missing_notes:\(missingNoteIDs.count)," +
                "missing_note_hashes:\(missingHashes)," +
                "manifest_batches:\(bootstrap.coveredBatchIDs.count)"
            )
            for (batchIndex, batchID) in bootstrap.withheldHistoricalBatchIDs
                .sorted(by: { $0.uuidString < $1.uuidString }).enumerated() {
                let manifestEntry = bootstrap.snapshot.historyCoverage.first {
                    $0.batchID == batchID
                }
                let cause: String
                if let manifestEntry {
                    if manifestEntry.noteIDs.isEmpty {
                        cause = "empty_history"
                    } else if !manifestEntry.noteIDs.isSubset(
                        of: bootstrap.sequenceBaselineCoveredNoteIDs
                    ) {
                        cause = "missing_note_baseline"
                    } else {
                        cause = "unclassified"
                    }
                } else {
                    cause = "absent_from_manifest"
                }
                let relatedNoteHashes = manifestEntry.map {
                    $0.noteIDs.intersection(missingNoteIDs)
                        .map { Self.diagnosticHash($0.uuidString) }
                        .sorted().joined(separator: ",")
                } ?? ""
                // The frozen batch is already owned by this bootstrap. Inspect its
                // reference IDs without reading or changing either production store.
                // This distinguishes an omitted missing-note reference from an
                // empty history entry without disclosing note content or raw IDs.
                let frozenBatch = bootstrap.frozenBatch(for: batchID)
                let referencedNoteIDs = Set(frozenBatch?.changes.map(\.noteID) ?? [])
                let absentReferenceNoteIDs = referencedNoteIDs.subtracting(expectedNoteIDs)
                let absentReferenceHashes = absentReferenceNoteIDs
                    .map { Self.diagnosticHash($0.uuidString) }
                    .sorted().joined(separator: ",")
                let frozenOriginHash = frozenBatch.map {
                    Self.diagnosticHash($0.originDeviceID.uuidString)
                } ?? "unknown"
                lines.append(
                    "peer[\(index)]_withheld[\(batchIndex)]=batch:" +
                    Self.diagnosticHash(batchID.uuidString) +
                    ",cause:\(cause),missing_note_hashes:\(relatedNoteHashes)," +
                    "frozen_origin_hash:\(frozenOriginHash)," +
                    "frozen_changes:\(frozenBatch?.changes.count ?? -1)," +
                    "referenced_notes:\(referencedNoteIDs.count)," +
                    "absent_reference_count:\(absentReferenceNoteIDs.count)," +
                    "absent_note_hashes:\(absentReferenceHashes)"
                )
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func diagnosticHash(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(("myram.mac.sync-diagnostics.v1:" + raw).utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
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
    /// connecting the connected peer for that device when the test has not.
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
        connectedPeersProvider().first { MacSyncPeerIdentity(peerID: $0).deviceID == peerDeviceID }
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

    func beginBootstrapForTesting(to peerID: MCPeerID) {
        beginBootstrapAfterLocalOwnershipPreflight(to: peerID)
    }

    func beginReconnectBootstrapForTesting(to peerID: MCPeerID) async {
        await beginBootstrap(to: peerID)
    }

    func handleBootstrapAcknowledgementForTesting(
        _ acknowledgement: SyncPeerBootstrapAcknowledgement,
        from peerID: MCPeerID
    ) async {
        await handleBootstrapAcknowledgement(acknowledgement, from: peerID)
    }

    func inboundFormattingBaselineForTesting(
        peerDeviceID: String
    ) -> Set<SyncBatchNoteID> {
        inboundFormattingBaselineCoveredNoteIDsByPeerDeviceID[peerDeviceID] ?? []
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

    func bootstrapStateForTesting(peerDeviceID: String) -> SyncPeerBootstrapPendingState? {
        bootstrapStateByPeerDeviceID[peerDeviceID]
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

    /// Announces bootstrap and structural marks without pinned text, keeping
    /// any announced batch schemas (v1 only otherwise).
    func handleBootstrapCapabilityAnnouncementForTesting(from peerID: MCPeerID) {
        let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        let current = peerCapabilityRegistry.currentConnectionAnnouncement(forPeerDeviceID: deviceID)
        announceCapabilitiesForTesting(SyncPeerBootstrapCapabilityAnnouncement(
            pinnedTextTransferSchemaVersion: nil, batchSchemas: current?.batchSchemas ?? "1"),
            forPeerDeviceID: deviceID)
        bootstrapCapabilityResolutionTasks.removeValue(forKey: deviceID)?.cancel()
        if connectedPeersProvider().contains(peerID) {
            beginBootstrapAfterLocalOwnershipPreflight(to: peerID)
        }
    }

#if DEBUG
    func connectPinnedTextTransferPeerForTesting(_ peer: MCPeerID) async {
        if connectionLedger.connection(for: peer) == nil {
            connectionLedger.recordState(.connected, for: peer)
        }
        await handleBootstrapCapabilityAnnouncement(
            .init(pinnedTextTransferSchemaVersion: SyncPinnedTextTransferTransportCapability.schemaVersion),
            from: peer, connection: connectionLedger.connection(for: peer))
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

    func permitsPinnedTextTransferForTesting(with peerID: MCPeerID) -> Bool {
        permitsPinnedTextTransfer(with: peerID)
    }
#endif

    func resolveBootstrapCapabilityFallbackForTesting(peerID: MCPeerID) async {
        await resolveBootstrapCapabilityFallback(for: peerID)
    }

    func setBootstrapRetryDelayNanosecondsForTesting(_ values: [UInt64]) {
        bootstrapRetryDelayNanoseconds = values
    }

    func setBatchAckRetryDelaysForTesting(_ values: [UInt64]) {
        precondition(!values.isEmpty)
        batchAckRetryDelays = values
    }

    func unsentBatchQueueSnapshotForTesting() -> FileBackedSyncBatchQueueSnapshot {
        unsentBatches.snapshot()
    }

    /// Starts the retained nearby-sync transports exactly once after startup migration succeeds.
    func startNetworkingIfNeeded() {
        guard networkingLifecycle == .idle else { return }
        networkingLifecycle = .running
        transportDiagnostics.record("networking.start", session: session)
        startAdvertisingOperation()
        startBrowsingOperation()
        flushLegacyPending()
    }

    /// Terminal process shutdown; discovery cannot reopen this retained session.
    /// disconnect() requests departure but does not promise remote GCK retirement.
    func stopNetworking() {
        guard networkingLifecycle != .stopped else { return }
        transportDiagnostics.record("networking.stop", session: session)
        networkingLifecycle = .stopped
        outstandingPinnedTextTransfers.reset()
        cancelLegacyRetry()
        batchAckRetryTasks.values.forEach { $0.cancel() }
        batchAckRetryTasks.removeAll()
        batchAckRetryAttempts.removeAll()
        readyBatchTask?.cancel()
        bootstrapCapabilityResolutionTasks.values.forEach { $0.cancel() }
        bootstrapRetryTasks.values.forEach { $0.cancel() }
        advertiser.delegate = nil
        browser.delegate = nil
        session.delegate = nil
        let pendingInvitations = pendingReplacementInvitations.values
        pendingReplacementInvitations.removeAll()
        pendingIncomingInvitationByDeviceID.removeAll()
        pendingOutgoingInvitationByDeviceID.removeAll()
        invitationRoleByPeerID.removeAll()
        pendingInvitations.forEach { $0.handler(false, nil) }
        stopAdvertisingOperation()
        stopBrowsingOperation()
        disconnectSessionOperation()
        connectedPeers = []
        availablePeers = []
    }

    private func sendTransportData(
        _ data: Data, _ peers: [MCPeerID], _ mode: MCSessionSendDataMode
    ) throws {
        try runtimeConfiguration.requireApplicationSync()
        guard networkingLifecycle != .stopped else { throw CancellationError() }
        if exclusivePeerCaptureMode {
            guard exclusiveCaptureSessionIsReady,
                  peers.count == 1,
                  peers.first == authorizedCapturePeer?.peerID else {
                throw CancellationError()
            }
        }
        transportDiagnostics.record("application.send", session: session, detail: "bytes=\(data.count)")
        try sendBatchDataOperation(data, peers, mode)
    }

    func invite(_ peer: MacSyncDiscoveredPeer) {
        guard networkingLifecycle != .stopped, permitsCapturePeer(peer.peerID) else { return }
        guard !exclusivePeerCaptureMode || connectedPeersProvider().isEmpty else { return }
        guard !connectedPeersProvider().contains(peer.peerID) else {
            lastConnectionEvent = "Connected: \(peer.displayName)"
            return
        }
        // Updated iPhones own invitation initiation for both first pairing and reconnect.
        // An advertised role is a routing hint, not an authentication credential.
        guard !requiresIPhoneInitiation(peer) else {
            lastConnectionEvent = "Pair from iPhone: \(peer.displayName)"
            transportDiagnostics.record("invitation.mac.outgoingSuppressed", session: session, peer: peer.peerID)
            return
        }
        guard availablePeers.contains(where: {
            $0.deviceID == peer.deviceID && $0.peerID == peer.peerID
        }), pendingOutgoingInvitationByDeviceID[peer.deviceID] == nil else {
            return
        }
        pendingOutgoingInvitationByDeviceID[peer.deviceID] = peer.peerID
        lastConnectionEvent = "Inviting \(peer.displayName)"
        transportDiagnostics.record("invitation.outgoing", session: session, peer: peer.peerID)
        invitePeerOperation(
            peer.peerID,
            SyncBatchPeerCapabilityCodec.productionInvitationContext,
            12
        )
    }

    func record(_ capturedChanges: [SyncConvergenceCapturedLocalChange], at date: Date = .now) async {
        guard applicationSyncEnabled else { return }
        if !capturedChanges.isEmpty {
            localCaptureGeneration &+= 1
        }
        await accumulator.record(capturedChanges, at: date)
        await updateSequenceReservationIssue()
    }

    func record(_ capturedChange: SyncConvergenceCapturedLocalChange, at date: Date = .now) async {
        await record([capturedChange], at: date)
    }

    func recordAndTakeBoundaryObligations(
        adding capturedChanges: [SyncConvergenceCapturedLocalChange],
        affecting noteID: UUID,
        at date: Date = .now
    ) async throws -> SyncPreparedLocalObligationCollection? {
        guard applicationSyncEnabled else { return nil }
        if !capturedChanges.isEmpty {
            localCaptureGeneration &+= 1
        }
        do {
            let collection = try await accumulator.recordAndPrepareBoundaryCollection(
                adding: capturedChanges,
                affecting: noteID,
                at: date
            )
            await updateSequenceReservationIssue()
            return collection
        } catch {
            lastErrorMessage = Self.capturePreparationFailureMessage
            throw error
        }
    }

    func takePendingLocalObligationsIfAffecting(
        noteID: UUID
    ) async throws -> SyncPreparedLocalObligationCollection? {
        guard applicationSyncEnabled else { return nil }
        do {
            return try await accumulator.takePendingObligationCollectionIfAffecting(noteID: noteID)
        } catch {
            lastErrorMessage = Self.capturePreparationFailureMessage
            throw error
        }
    }

    func admitPreparedLocalObligations(
        _ collection: SyncPreparedLocalObligationCollection
    ) async -> SyncConvergenceLocalObligationCollectionAdmissionResult {
        guard let convergenceCoordinator else {
            let result: SyncConvergenceLocalObligationCollectionAdmissionResult =
                .terminal(.blocked(
                    SyncBatchDrainFailure(
                        batchID: collection.primary.id,
                        kind: .queuePersistence
                    )
                ))
            await accumulator.reportPreparedCollectionAdmissionResult(
                token: collection.token,
                result: result
            )
            return result
        }

        let result = await convergenceCoordinator.admitLocalObligations(collection)
        switch result {
        case .admitted:
            guard await accumulator.commitPreparedCollection(
                token: collection.token
            ) else {
                return .terminal(.blocked(
                    SyncBatchDrainFailure(
                        batchID: collection.primary.id,
                        kind: .queuePersistence
                    )
                ))
            }
        case .retryableCapacity, .retryablePersistenceFailure, .terminal:
            await accumulator.reportPreparedCollectionAdmissionResult(
                token: collection.token,
                result: result
            )
        }
        return result
    }

    private static let capturePreparationFailureMessage =
        "Nearby sync cannot prepare pending local changes. Local edits remain retained; bootstrap is blocked."

    private func handlePreparedLocalObligations(
        _ collection: SyncPreparedLocalObligationCollection
    ) async {
        guard applicationSyncEnabled, let convergenceCoordinator else { return }
        switch await admitPreparedLocalObligations(collection) {
        case .admitted:
            await convergenceCoordinator.resumePendingWork()
        case .retryableCapacity, .retryablePersistenceFailure:
            markConvergenceWaiting()
        case .terminal(let outcome):
            await convergenceCoordinator.handleTerminalLocalAdmission(
                outcome,
                sourceBatch: collection.primary.batch
            )
        }
    }

    private func updateSequenceReservationIssue() async {
        if let issue = await accumulator.takeLastSequenceReservationIssue() {
            lastErrorMessage = SyncBatchSequenceIssueDescription.message(for: issue)
        }
    }

    func flushPendingBatch() {
        guard applicationSyncEnabled else { return }
        flushLegacyPending()
        Task {
            await accumulator.emitReadyBatches(at: .now)
            await flushUnsentBatches()
            await convergenceCoordinator?.resumePendingWork()
        }
    }

    func acceptLocalBatch(_ batch: SyncBatch) async throws {
        try runtimeConfiguration.requireApplicationSync()
        try validateDurableAdmission(batch)
        do {
            try unsentBatches.enqueueDurably(batch)
        } catch {
            lastErrorMessage = "Unable to save nearby sync changes for retry."
            throw error
        }
        await flushUnsentBatches()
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

    private func sendQueuedBatch(
        _ batch: SyncBatch,
        connectedPeers: [MCPeerID]
    ) async -> Bool {
        guard networkingLifecycle != .stopped else { return false }
        guard unsentBatches.contains(batch.id) else { return true }
        guard !isWithheldByPinnedTextTransfer(batch, connectedPeers: connectedPeers) else { return false }
        guard !exclusivePeerCaptureMode || exclusiveCaptureSessionIsReady else { return false }
        let deliveryRepresentation =
            SyncBatchDeliveryPartitionPlanner.classification(of: batch.changes)
        let structuralMarkNoteID: UUID? = {
            guard deliveryRepresentation == .structuralMarkV3,
                  batch.changes.count == 1 else { return nil }
            return batch.changes[0].noteID
        }()
        let eligiblePeers = connectedPeers.filter { peerID in
            let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
            guard peerCapabilityRegistry.isBootstrapCapabilityResolved(
                forPeerDeviceID: deviceID
            ) else { return false }
            guard peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                forPeerDeviceID: deviceID
            ) else { return true }
            guard let state = bootstrapStateByPeerDeviceID[deviceID],
                  state.permitsOrdinarySync(for: batch) else { return false }
            if deliveryRepresentation == .structuralMarkV3 {
                guard let structuralMarkNoteID,
                      peerCapabilityRegistry.hasExplicitCurrentSessionStructuralMarkSupport(
                        forPeerDeviceID: deviceID
                      ),
                      state.outboundAcknowledgedFormattingNoteIDs.contains(structuralMarkNoteID) else {
                    return false
                }
            }
            return true
        }
        let plannerPeers = eligiblePeers.enumerated().map { index, peerID in
            let identity = MacSyncPeerIdentity(peerID: peerID)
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
        case .withhold:
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchSendDeferred,
                batchID: String(describing: batch.id),
                itemCount: connectedPeers.count,
                outcome: "routingWithheld"
            )
            return false
        }

        guard !recipients.isEmpty else { return false }
        var reservations: [(peerID: MCPeerID, reservation: SyncBatchOutstandingDeliveryTracker.Reservation)] = []
        for peerID in recipients {
            let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
            if let reservation = outstandingBatchDeliveries.reserve(
                batch.id,
                forPeerDeviceID: deviceID
            ) {
                reservations.append((peerID, reservation))
            }
        }
        // A durable attempted delivery needs a retry owner even if the send
        // throws or another flush already holds its session reservation.
        scheduleBatchAckRetry(for: batch.id)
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
            try sendTransportData(data, pendingRecipients, .reliable)
            for deviceID in recipientDeviceIDs {
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchSendSucceeded,
                    batchID: String(describing: batch.id),
                    peerDeviceID: deviceID,
                    itemCount: batch.changes.count,
                    outcome: "awaitingAcknowledgement"
                )
            }
            lastSyncAt = batch.createdAt
            lastErrorMessage = nil
            return true
        } catch {
            for entry in reservations {
                outstandingBatchDeliveries.release(entry.reservation)
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchSendFailed,
                    batchID: String(describing: batch.id),
                    peerDeviceID: entry.reservation.peerDeviceID,
                    itemCount: batch.changes.count,
                    outcome: "transportFailed"
                )
            }
            lastErrorMessage = "Unable to sync nearby batch changes."
            return false
        }
    }

    /// Re-drive exactly the retained batch identity after a missing ACK. The
    /// receiver's durable batch-ID deduplication makes redelivery idempotent.
    private func scheduleBatchAckRetry(for batchID: SyncBatchID) {
        guard networkingLifecycle != .stopped,
              unsentBatches.contains(batchID),
              !connectedPeersProvider().isEmpty,
              batchAckRetryTasks[batchID] == nil else {
            return
        }
        let index = min(
            batchAckRetryAttempts[batchID, default: 0],
            batchAckRetryDelays.count - 1
        )
        let delay = batchAckRetryDelays[index]
        batchAckRetryTasks[batchID] = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delay) }
            catch { return }
            guard !Task.isCancelled else { return }
            await self?.retryUnacknowledgedBatch(batchID)
        }
    }

    private func cancelBatchAckRetry(for batchID: SyncBatchID) {
        batchAckRetryTasks.removeValue(forKey: batchID)?.cancel()
        batchAckRetryAttempts.removeValue(forKey: batchID)
    }

    private func retryUnacknowledgedBatch(_ batchID: SyncBatchID) async {
        // Remove the expired task without cancelling the retry that is now
        // executing. A failed send may have released every session reservation.
        batchAckRetryTasks.removeValue(forKey: batchID)
        guard networkingLifecycle != .stopped,
              unsentBatches.contains(batchID),
              !connectedPeersProvider().isEmpty else {
            batchAckRetryAttempts.removeValue(forKey: batchID)
            return
        }
        batchAckRetryAttempts[batchID] = min(
            batchAckRetryAttempts[batchID, default: 0] + 1,
            batchAckRetryDelays.count - 1
        )
        // Release only the session delivery lease, never the durable queue entry.
        outstandingBatchDeliveries.release(batchID)
        await flushUnsentBatches()
        // Earlier queued work can stop the flush before this batch is reached.
        // Preserve the retry owner until durable dequeue or loss of connectivity.
        scheduleBatchAckRetry(for: batchID)
    }

    /// Match the iOS publication fence: ordinary history cannot bypass a
    /// pending group or reach a peer without an acknowledged complete baseline.
    private func ordinaryWithheldNoteIDs(for peers: [MCPeerID]) throws -> Set<UUID> {
        let pending = try legacyOutboundOwner.pendingTransferNoteIDs()
        let protected = try legacyOutboundOwner.protectedTransferNoteIDs()
        guard peers.count == 1, let peer = peers.first, permitsPinnedTextTransfer(with: peer),
              let state = bootstrapStateByPeerDeviceID[MacSyncPeerIdentity(peerID: peer).deviceID],
              state.snapshot.pinnedTextSchemaVersion != nil else { return pending.union(protected) }
        let covered = state.snapshot.protectedNoteIDs
            .intersection(state.sequenceBaselineCoveredNoteIDs)
            .intersection(state.outboundAcknowledgedFormattingNoteIDs)
        return pending.union(protected.subtracting(covered))
    }

    private func isWithheldByPinnedTextTransfer(_ batch: SyncBatch, connectedPeers: [MCPeerID]) -> Bool {
        guard let withheld = try? ordinaryWithheldNoteIDs(for: connectedPeers) else { return true }
        return !withheld.isDisjoint(with: Set(batch.changes.map(\.noteID)))
    }

    private func isIntentionallyWithheldBootstrapBatch(
        _ batch: SyncBatch,
        connectedPeers: [MCPeerID]
    ) -> Bool {
        guard !connectedPeers.isEmpty else { return false }
        return connectedPeers.allSatisfy { peerID in
            let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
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
            let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
            if peerCapabilityRegistry.hasExplicitCurrentSessionStructuralMarkSupport(
                forPeerDeviceID: deviceID
            ) {
                count += 1
            }
        }
        return structurallyCapablePeerCount != 1
    }

    private func flushUnsentBatches() async {
        guard applicationSyncEnabled, networkingLifecycle != .stopped else { return }
        guard !exclusivePeerCaptureMode || exclusiveCaptureSessionIsReady else { return }
        guard !unsentBatches.isEmpty else { return }
        let connectedPeers = connectedPeersProvider()

        for batch in unsentBatches.pendingBatches {
            if await sendQueuedBatch(batch, connectedPeers: connectedPeers) {
                continue
            }
            if isWithheldByPinnedTextTransfer(batch, connectedPeers: connectedPeers)
                || isIntentionallyWithheldBootstrapBatch(batch, connectedPeers: connectedPeers)
                || isIntentionallyWithheldStructuralMarkBatch(
                    batch,
                    connectedPeers: connectedPeers
                ) {
                continue
            }
            break
        }
    }

    private func handleBatchAcknowledgement(
        _ acknowledgement: SyncBatchAcknowledgement,
        from peerID: MCPeerID
    ) async {
        let peerDeviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        MyRAMSyncBenchmarkTelemetry.shared.record(
            .batchAcknowledgementReceived,
            batchID: String(describing: acknowledgement.batchID),
            peerDeviceID: peerDeviceID
        )
        let wasQueued = unsentBatches.contains(acknowledgement.batchID)
        unsentBatches.removeAll(withIDs: [acknowledgement.batchID])
        if !unsentBatches.contains(acknowledgement.batchID) {
            cancelBatchAckRetry(for: acknowledgement.batchID)
        }
        let didDequeue = wasQueued && !unsentBatches.contains(acknowledgement.batchID)
        if didDequeue {
            outstandingBatchDeliveries.release(acknowledgement.batchID)
            await convergenceCoordinator?.resumePendingWork()
            await flushUnsentBatches()
        }
    }

    private func enqueueBatchAcknowledgement(
        batchID: SyncBatchID,
        peerDeviceID: String
    ) {
        acknowledgementOutbox.enqueue(batchID, forPeerDeviceID: peerDeviceID)
        flushBatchAcknowledgements(forPeerDeviceID: peerDeviceID)
    }

    private func flushBatchAcknowledgements(forPeerDeviceID peerDeviceID: String) {
        guard !exclusivePeerCaptureMode || exclusiveCaptureSessionIsReady else { return }
        let connectedPeers = connectedPeersProvider()
        guard let peerID = connectedPeers.first(where: {
            MacSyncPeerIdentity(peerID: $0).deviceID == peerDeviceID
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
                try sendTransportData(data, [peerID], .reliable)
                acknowledgementOutbox.remove(batchID, forPeerDeviceID: peerDeviceID)
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchAcknowledgementSent,
                    batchID: String(describing: batchID),
                    peerDeviceID: peerDeviceID
                )
            } catch {
                let peerStillConnected = connectedPeersProvider().contains {
                    MacSyncPeerIdentity(peerID: $0).deviceID == peerDeviceID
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

    private func beginBootstrap(to peerID: MCPeerID) async {
        guard applicationSyncEnabled else { return }
        let identity = MacSyncPeerIdentity(peerID: peerID)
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
        guard convergenceCoordinator != nil else {
            lastErrorMessage = "Unable to prepare nearby bootstrap state."
            return
        }
        // A changing capture gets a bounded retry; it never publishes a stale generation.
        for _ in 0..<3 {
            let captureGeneration = localCaptureGeneration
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
            guard captureGeneration == localCaptureGeneration else { continue }
            do {
                let protectedCapable = permitsPinnedTextTransfer(with: peerID)
                let formattingCapable = peerCapabilityRegistry
                    .hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: identity.deviceID)
                let candidateOwnership = try SyncPeerBootstrapOwnershipCandidate(
                    unsentSnapshot: unsentBatches.snapshot(),
                    localObligationSnapshot: localBootstrapOwnershipSnapshot()
                )
                let candidateBaseSnapshot = protectedCapable ? try legacyOutboundOwner.buildProtectedBootstrapSnapshot() : try SyncPeerBootstrapSnapshotPersistence.build(from: context)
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
                let secondCaptureGeneration = localCaptureGeneration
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
                guard secondCaptureGeneration == localCaptureGeneration else { continue }
                guard applicationSyncEnabled,
                      peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                        forPeerDeviceID: identity.deviceID
                      ), formattingCapable == peerCapabilityRegistry
                        .hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: identity.deviceID)
                else { return }
                guard protectedCapable == (permitsPinnedTextTransfer(with: peerID)) else { continue }
                let capturedOwnership = try SyncPeerBootstrapOwnershipCandidate(
                    unsentSnapshot: unsentBatches.snapshot(),
                    localObligationSnapshot: localBootstrapOwnershipSnapshot()
                )
                let baseSnapshot = protectedCapable ? try legacyOutboundOwner.buildProtectedBootstrapSnapshot() : try SyncPeerBootstrapSnapshotPersistence.build(from: context)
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
                attemptBootstrapSnapshotTransmission(to: peerID, expectedSnapshotID: snapshot.id)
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
        guard let convergenceCoordinator else {
            return .terminal(.blocked(
                SyncBatchDrainFailure(batchID: nil, kind: .queuePersistence)
            ))
        }
        let captureGeneration = localCaptureGeneration

        let pending: SyncPreparedLocalObligationCollection?
        do {
            pending = try await accumulator.takePendingObligationCollectionNow()
        } catch {
            lastErrorMessage = Self.capturePreparationFailureMessage
            return .terminal(.blocked(SyncBatchDrainFailure(
                batchID: await accumulator.pendingBatchID(),
                kind: .invalidMergePlan
            )))
        }
        if let collection = pending {
            switch await admitPreparedLocalObligations(collection) {
            case .admitted:
                break
            case .retryableCapacity, .retryablePersistenceFailure:
                return .retryablePending
            case .terminal(let outcome):
                return .terminal(outcome)
            }
        }

        let outcome = await convergenceCoordinator.resumePendingWorkOutcome()
        switch outcome {
        case .blocked(let failure) where failure.kind == .queueCapacity:
            // Bootstrap can release unsent capacity while the complete local
            // obligation remains durable and is included in frozen ownership.
            break
        case .blocked, .quarantined:
            return .terminal(outcome)
        case .pending, .alreadyDraining:
            return .retryablePending
        case .drained, .deferred:
            break
        }

        let remaining: SyncPreparedLocalObligationCollection?
        do {
            remaining = try await accumulator.takePendingObligationCollectionNow()
        } catch {
            lastErrorMessage = Self.capturePreparationFailureMessage
            return .terminal(.blocked(SyncBatchDrainFailure(
                batchID: await accumulator.pendingBatchID(),
                kind: .invalidMergePlan
            )))
        }
        guard captureGeneration == localCaptureGeneration,
              remaining == nil else {
            return .retryablePending
        }
        return .ready
    }

    private func scheduleBootstrapPreflightRetry(to peerID: MCPeerID) {
        let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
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
            guard self.connectedPeersProvider().contains(peerID),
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

    private func beginBootstrapAfterLocalOwnershipPreflight(to peerID: MCPeerID) {
        guard applicationSyncEnabled else { return }
        let identity = MacSyncPeerIdentity(peerID: peerID)
        guard peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
            forPeerDeviceID: identity.deviceID
        ) else { return }
        if let state = bootstrapStateByPeerDeviceID[identity.deviceID] {
            guard !state.ordinarySyncReady else { return }
            scheduleBootstrapRetryIfNeeded(to: peerID, expectedSnapshotID: state.snapshotID)
            return
        }
        do {
            let formattingCapable = peerCapabilityRegistry
                .hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: identity.deviceID)
            let ownership = try SyncPeerBootstrapOwnershipCandidate(
                unsentSnapshot: unsentBatches.snapshot(),
                localObligationSnapshot: localBootstrapOwnershipSnapshot()
            )
            let baseSnapshot = permitsPinnedTextTransfer(with: peerID)
                ? try legacyOutboundOwner.buildProtectedBootstrapSnapshot() : try SyncPeerBootstrapSnapshotPersistence.build(from: context)
            let snapshot = (formattingCapable ? baseSnapshot : baseSnapshot.withoutFormattingPayload())
                .attachingOrdinaryHistoryCoverage(
                    for: ownership, includeStructuralMarks: formattingCapable
                )
            bootstrapStateByPeerDeviceID[identity.deviceID] = SyncPeerBootstrapPendingState(
                snapshot: snapshot, ownershipCandidate: ownership,
                withheldHistoricalBatchIDs: [], ordinarySyncReady: false, retryAttempt: 0
            )
            attemptBootstrapSnapshotTransmission(to: peerID, expectedSnapshotID: snapshot.id)
        } catch {
            lastErrorMessage = "Unable to prepare nearby bootstrap state."
        }
    }

    private func localBootstrapOwnershipSnapshot() -> FileBackedSyncBatchQueueSnapshot {
        convergenceCoordinator?.localBootstrapOwnershipSnapshot()
            ?? FileBackedSyncBatchQueueSnapshot(pendingBatches: [], health: .healthy)
    }

    private func attemptBootstrapSnapshotTransmission(
        to peerID: MCPeerID,
        expectedSnapshotID: UUID
    ) {
        let identity = MacSyncPeerIdentity(peerID: peerID)
        guard connectedPeersProvider().contains(peerID),
              peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                forPeerDeviceID: identity.deviceID
              ),
              var state = bootstrapStateByPeerDeviceID[identity.deviceID],
              state.snapshotID == expectedSnapshotID,
              !state.ordinarySyncReady else {
            return
        }

        if state.snapshot.pinnedTextSchemaVersion != nil {
            guard permitsPinnedTextTransfer(with: peerID) else { return }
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
            try sendTransportData(data, [peerID], .reliable)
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
        let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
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
            self.attemptBootstrapSnapshotTransmission(
                to: peerID,
                expectedSnapshotID: expectedSnapshotID
            )
        }
    }

    private func receiveBootstrapSnapshot(
        _ snapshot: SyncPeerBootstrapSnapshot,
        from peerID: MCPeerID
    ) async {
        guard applicationSyncEnabled else { return }
        let peerDeviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        let deviceID = peerDeviceID
        if snapshot.pinnedTextSchemaVersion != nil {
            guard permitsPinnedTextTransfer(with: peerID) else { return }
            completePinnedTextTransfersRepresented(in: snapshot, from: peerID)
        }
        inboundProtectedBootstrapNoteIDsByPeerDeviceID[deviceID] = nil
        let formattingCapable = peerCapabilityRegistry
            .hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: deviceID)
        if let retained = pendingReceivedBootstrapByPeerDeviceID[peerDeviceID],
           retained.snapshot.id != snapshot.id {
            pendingReceivedBootstrapByPeerDeviceID.removeValue(forKey: peerDeviceID)
        }
        let disposition: SyncPeerBootstrapApplyDisposition
        do {
            guard let convergenceCoordinator else {
                lastErrorMessage = "Unable to apply nearby bootstrap state."
                return
            }
            disposition = try convergenceCoordinator.applyBootstrapSnapshot(snapshot, to: context)
        } catch {
            lastErrorMessage = "Unable to apply nearby bootstrap state."
            return
        }

        if disposition.presentationRefreshRequired {
            convergenceCoordinator?.refreshAfterBootstrap()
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
            pendingReceivedBootstrapByPeerDeviceID.removeValue(forKey: peerDeviceID)
        } else {
            pendingReceivedBootstrapByPeerDeviceID[peerDeviceID] = PendingReceivedBootstrap(
                snapshot: snapshot,
                peerID: peerID
            )
        }

        do {
            let payload = try JSONEncoder().encode(acknowledgement)
            let data = try MultipeerSyncMessageCoding.encode(
                kind: snapshot.acknowledgementWireKind,
                payload: payload
            )
            try sendTransportData(data, [peerID], .reliable)
        } catch {
            lastErrorMessage = "Unable to confirm nearby bootstrap state."
            return
        }
        for batchID in acknowledgement.coveredBatchIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchAcknowledgementSent, batchID: batchID.uuidString,
                peerDeviceID: peerDeviceID, outcome: "bootstrapCoverage",
                detail: acknowledgement.benchmarkDetail
            )
        }
        var persistedIncomingBatchIDsFromPeer: Set<SyncBatchID> = []
        if let originDeviceID = UUID(uuidString: peerDeviceID),
           let convergenceCoordinator {
            // Pending incoming work survives relaunch, but its transient ACK peer map does not.
            // Rebind only batches whose durable origin matches this authenticated peer before redrive.
            persistedIncomingBatchIDsFromPeer = convergenceCoordinator.pendingIncomingBatchIDs(
                forOriginDeviceID: originDeviceID
            )
            for batchID in persistedIncomingBatchIDsFromPeer
                where acknowledgementPeerByRemoteBatchID[batchID] == nil
            {
                acknowledgementPeerByRemoteBatchID[batchID] = peerDeviceID
            }
        }

        lastErrorMessage = nil
        if let convergenceCoordinator {
            let completion = await convergenceCoordinator.resumePendingWorkAwaitingDrainOwnership()
            await retainCompletedRemoteBatchAcknowledgements(
                completion.successfullyCompletedBatchIDs
                    .intersection(persistedIncomingBatchIDsFromPeer)
            )
        }
    }

    private func handleBootstrapAcknowledgement(
        _ acknowledgement: SyncPeerBootstrapAcknowledgement,
        from peerID: MCPeerID,
        protectedWire: Bool = false
    ) async {
        guard applicationSyncEnabled else { return }
        let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        guard peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
            forPeerDeviceID: deviceID
        ), var state = bootstrapStateByPeerDeviceID[deviceID],
              state.snapshotID == acknowledgement.snapshotID,
              protectedWire == (state.snapshot.pinnedTextSchemaVersion != nil) else { return }
        if protectedWire { guard permitsPinnedTextTransfer(with: peerID) else { return } }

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
                guard let convergenceCoordinator else {
                    lastErrorMessage = "Unable to update pending local sync queue."
                    return
                }
                try convergenceCoordinator.removeLocalBootstrapOwnership(withIDs: coveredBatchIDs)
            }
            let remainingOwnership = try SyncPeerBootstrapOwnershipCandidate(
                unsentSnapshot: unsentBatches.snapshot(),
                localObligationSnapshot: localBootstrapOwnershipSnapshot()
            )
            guard remainingOwnership.batchIDs.isDisjoint(with: coveredBatchIDs) else {
                lastErrorMessage = "Unable to update pending local sync queue."
                return
            }
            if protectedWire {
                // Sequence coverage no longer implies equal pins: only the peer's
                // exact committed projection proves it holds these marker states.
                try legacyOutboundOwner.retireCoveredLegacyMarkerHistory(snapshot: state.snapshot,
                    protectedNoteIDs: fullLegacyCoverage)
            }
            outstandingBatchDeliveries.release(coveredBatchIDs)
            for batchID in coveredBatchIDs where !unsentBatches.contains(batchID) {
                cancelBatchAckRetry(for: batchID)
            }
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
        await flushUnsentBatches()
        await convergenceCoordinator?.resumePendingWork()
        if protectedWire { flushLegacyPending() }
    }

    private func sendBootstrapCapabilityAnnouncement(to peerID: MCPeerID) {
        guard applicationSyncEnabled else { return }
        do {
            let payload = try JSONEncoder().encode(SyncPeerBootstrapCapabilityAnnouncement(
                verificationCandidate: verificationCandidate))
            let data = try MultipeerSyncMessageCoding.encode(
                kind: .bootstrapCapability,
                payload: payload
            )
            try sendTransportData(data, [peerID], .reliable)
        } catch {
            lastErrorMessage = "Unable to announce nearby bootstrap capability."
        }
    }

    func resumeBootstrapAfterConflictResolution() async {
        guard applicationSyncEnabled else { return }
        let connectedDeviceIDs = Set(
            connectedPeersProvider().map { MacSyncPeerIdentity(peerID: $0).deviceID }
        )
        let pending = pendingReceivedBootstrapByPeerDeviceID
            .filter { connectedDeviceIDs.contains($0.key) }
            .map(\.value)

        for entry in pending {
            await receiveBootstrapSnapshot(entry.snapshot, from: entry.peerID)
        }
    }

    private func handlePeerDisconnect(peerDeviceID: String) {
        // A retry belongs to the durable batch, not to a particular peer.
        // Losing one peer must not strand a delivery to a remaining peer.
        if !connectedPeersProvider().contains(where: {
            MacSyncPeerIdentity(peerID: $0).deviceID != peerDeviceID
        }) {
            batchAckRetryTasks.values.forEach { $0.cancel() }
            batchAckRetryTasks.removeAll()
            batchAckRetryAttempts.removeAll()
        }
        bootstrapCapabilityResolutionTasks.removeValue(forKey: peerDeviceID)?.cancel()
        bootstrapRetryTasks.removeValue(forKey: peerDeviceID)?.cancel()
        bootstrapPreflightRetryAttemptByPeerDeviceID[peerDeviceID] = nil
        outstandingBatchDeliveries.invalidateSession(forPeerDeviceID: peerDeviceID)
        outstandingPinnedTextTransfers.invalidateSession(forPeerDeviceID: peerDeviceID)
        peerCapabilityRegistry.clearEndedConnectionEvidence(forPeerDeviceID: peerDeviceID)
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
        let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        // A message from an earlier connection of the same device can be
        // processed after a reconnect; it describes the earlier process and
        // changes nothing.
        guard let connection, connectionLedger.isCurrent(connection, for: peerID),
              connectedPeersProvider().contains(peerID),
              peerCapabilityRegistry.recordCurrentConnectionAnnouncement(
                announcement, forPeerDeviceID: deviceID, connection: connection) else { return }
        if permitsPinnedTextTransfer(with: peerID),
           bootstrapStateByPeerDeviceID[deviceID]?.snapshot.pinnedTextSchemaVersion == nil {
            bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
            bootstrapStateByPeerDeviceID.removeValue(forKey: deviceID)
        }
        bootstrapCapabilityResolutionTasks.removeValue(forKey: deviceID)?.cancel()
        if connectedPeersProvider().contains(peerID) {
            await beginBootstrap(to: peerID)
            if permitsPinnedTextTransfer(with: peerID) { flushLegacyPending() }
        }
    }

    private func startBootstrapCapabilityResolution(for peerID: MCPeerID) {
        let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        guard !peerCapabilityRegistry.isBootstrapCapabilityResolved(forPeerDeviceID: deviceID),
              bootstrapCapabilityResolutionTasks[deviceID] == nil else { return }
        bootstrapCapabilityResolutionTasks[deviceID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.resolveBootstrapCapabilityFallback(for: peerID)
        }
    }

    private func resolveBootstrapCapabilityFallback(for peerID: MCPeerID) async {
        let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        bootstrapCapabilityResolutionTasks.removeValue(forKey: deviceID)
        guard connectedPeersProvider().contains(peerID),
              !peerCapabilityRegistry.isBootstrapCapabilityResolved(forPeerDeviceID: deviceID) else {
            return
        }
        peerCapabilityRegistry.recordBootstrapSessionFallbackUnsupported(
            forPeerDeviceID: deviceID
        )
        await flushUnsentBatches()
    }

    func receive(_ batch: MacSyncBatch) {
        guard applicationSyncEnabled else { return }
        Task { _ = await processReceivedBatch(batch) }
    }

    private func processReceivedBatch(
        _ batch: MacSyncBatch
    ) async -> SyncConvergenceRemoteBatchDisposition {
        guard (try? SyncBatchAnchoredPayloadPolicy.validateInbound(batch)) != nil else {
            return .acknowledgementPermitted
        }
        return await convergenceCoordinator?.submitRemoteBatch(batch) ?? .acknowledgementPermitted
    }

    private func enqueueIncomingBatch(_ batch: SyncBatch, from peerID: MCPeerID) {
        let peerDeviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        let existingAcknowledgementPeerDeviceID = acknowledgementPeerByRemoteBatchID[batch.id]
        if let existingAcknowledgementPeerDeviceID,
           existingAcknowledgementPeerDeviceID != peerDeviceID {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchCaptureCompleted,
                batchID: String(describing: batch.id),
                peerDeviceID: peerDeviceID,
                outcome: "duplicateAlreadyDurablePeerMismatch"
            )
            return
        }
        guard pendingBatchReceives.begin(batch.id) else {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchCaptureCompleted,
                batchID: String(describing: batch.id),
                peerDeviceID: peerDeviceID,
                outcome: "duplicatePendingReceive"
            )
            return
        }
        if existingAcknowledgementPeerDeviceID != nil {
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchCaptureCompleted,
                batchID: String(describing: batch.id),
                peerDeviceID: peerDeviceID,
                outcome: "duplicateAlreadyDurableRetry"
            )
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
            let peerDeviceID = MacSyncPeerIdentity(peerID: work.peerID).deviceID
            let captured = convergenceCoordinator?.durablyCaptureIncomingBatch(work.batch) ?? false
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .batchCaptureCompleted,
                batchID: String(describing: work.batch.id),
                peerDeviceID: peerDeviceID,
                outcome: captured ? "captured" : "notCaptured"
            )
            if captured {
                acknowledgementPeerByRemoteBatchID[work.batch.id] = peerDeviceID
                let disposition = await processReceivedBatch(work.batch)
                MyRAMSyncBenchmarkTelemetry.shared.record(
                    .batchConvergenceCompleted,
                    batchID: String(describing: work.batch.id),
                    peerDeviceID: peerDeviceID,
                    outcome: String(describing: disposition)
                )
                if disposition == .acknowledgementPermitted {
                    await retainCompletedRemoteBatchAcknowledgements([work.batch.id])
                }
            }

            pendingBatchReceives.finish(work.batch.id)
            remember(work.peerID)
            lastConnectionEvent = "Received sync from \(displayName(for: work.peerID))"
        }

        isProcessingIncomingBatchWork = false
    }

    var pendingIncomingBatchCount: Int {
        convergenceCoordinator?.pendingIncomingBatchCount ?? 0
    }

    func clearConvergenceStatus(appliedBatch batch: SyncBatch?) {
        if let batch {
            lastSyncAt = batch.createdAt
        }
        lastErrorMessage = nil
        quarantinedWork = nil
    }

    func markConvergenceWaiting() {
        lastErrorMessage = nil
    }

    func markConvergenceBlocked(_ failure: SyncBatchDrainFailure) {
        lastErrorMessage = SyncBatchDrainFailureClassifier.userMessage(for: failure)
    }

    func markConvergenceQuarantined(_ work: SyncConvergenceQuarantinedWork) {
        quarantinedWork = work
        lastErrorMessage = "Some nearby sync work is quarantined until local evidence can be inspected."
    }

    /// The single process-owned mutation seam; success means durable local commit,
    /// not that a connected peer has already acknowledged delivery.
    @discardableResult
    func mutatePinnedText(noteID: UUID, _ mutation: MacLegacyOutboundOwner.Mutation) throws -> Bool {
        try runtimeConfiguration.requireApplicationSync()
        guard networkingLifecycle != .stopped else { throw CancellationError() }
        let changed = try legacyOutboundOwner.mutate(noteID: noteID, mutation)
        if changed {
            pinnedTextRevision &+= 1
            flushLegacyPending()
        }
        return changed
    }

    /// The editor entry point has the same journal owner as marker-only actions.
    /// Offline transfers remain durable; transport activation is never inferred
    /// from a connection or from the existence of a legacy peer.
    @discardableResult
    func commitPinnedTextTransfer(noteID: UUID, expectedBody: String,
                                  request: MacLegacyOutboundOwner.TransferRequest,
                                  operationIDReserver: any SyncOperationIDReserving = MyRAMSyncOperationIDAllocator.shared,
                                  validateEditor: () -> Bool,
                                  didCommit: (Note) -> Void) async throws -> Bool {
        try runtimeConfiguration.requireApplicationSync()
        guard pinnedTextTransferActivationEnabled, networkingLifecycle != .stopped else {
            throw CancellationError()
        }
        let changed = try await legacyOutboundOwner.captureAndCommitTransfer(
            noteID: noteID, expectedBody: expectedBody, request: request,
            operationIDReserver: operationIDReserver,
            validateEditor: {
                self.applicationSyncEnabled && self.pinnedTextTransferActivationEnabled &&
                    self.networkingLifecycle != .stopped && validateEditor()
            }, didCommit: didCommit)
        if changed {
            pinnedTextRevision &+= 1
            flushPendingBatch()
        }
        return changed
    }

    private func cancelLegacyRetry() {
        legacyRetryTask?.cancel()
        legacyRetryTask = nil
        legacyRetryAttempt = 0
    }

    private func scheduleLegacyRetry() {
        guard legacyRetryTask == nil, applicationSyncEnabled, hasConnectedPeers else { return }
        let delay = legacyRetryDelays[min(legacyRetryAttempt, legacyRetryDelays.count - 1)]
        legacyRetryAttempt = min(legacyRetryAttempt + 1, legacyRetryDelays.count - 1)
        legacyRetryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.legacyRetryTask = nil
            self.flushLegacyPending()
        }
    }

    private func permitsPinnedTextTransfer(with peerID: MCPeerID) -> Bool {
        let connected = connectedPeersProvider()
        guard applicationSyncEnabled, networkingLifecycle != .stopped,
              permitsCapturePeer(peerID), connected == [peerID] else { return false }
        return peerCapabilityRegistry.permitsPinnedTextTransfer(
            forPeerDeviceID: MacSyncPeerIdentity(peerID: peerID).deviceID,
            connectedPeerDeviceIDs: connected.map { MacSyncPeerIdentity(peerID: $0).deviceID },
            activationEnabled: pinnedTextTransferActivationEnabled
        )
    }

    private func dispatchPinnedTextTransfer(noteID: UUID, to peerID: MCPeerID) throws {
        guard permitsPinnedTextTransfer(with: peerID) else { return }
        let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
        let pendingNotes = try legacyOutboundOwner.pendingTransferNoteIDs()
        // A snapshot captured before the first transfer does not establish
        // its preimage. Invalidate it before any ordinary release. Reuse the
        // existing async ownership preflight, without restarting a valid retry.
        if !pendingNotes.isSubset(of: bootstrapStateByPeerDeviceID[deviceID]?.snapshot.pendingTransferBaselineNoteIDs ?? []) {
            bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
            bootstrapStateByPeerDeviceID.removeValue(forKey: deviceID)
            Task { @MainActor [weak self] in
                guard let self, self.permitsPinnedTextTransfer(with: peerID) else { return }
                await self.beginBootstrap(to: peerID)
            }
        }
        // Even without bootstrap coverage the exact delivery may recover an
        // already durable receipt. The receiving runtime cannot incorporate a
        // new group until its protected note baseline is covered.
        guard let delivery = try legacyOutboundOwner.prepareTransferDelivery(noteID: noteID) else { return }
        // A retry uses the exact durable delivery. Reuse prior session authority
        // if it exists; a failed first send cannot authorize an acknowledgement.
        let reservation = outstandingPinnedTextTransfers.reserve(delivery.id, forPeerDeviceID: deviceID)
        do {
            try sendTransportData(MultipeerSyncMessageCoding.encodePinnedTextTransfer(delivery), [peerID], .reliable)
        } catch {
            if let reservation { outstandingPinnedTextTransfers.release(reservation) }
            throw error
        }
    }

    private func receivePinnedTextTransfer(_ delivery: SyncConvergencePinnedTextTransferDelivery,
                                           from peerID: MCPeerID) async {
        guard permitsPinnedTextTransfer(with: peerID),
              UUID(uuidString: MacSyncPeerIdentity(peerID: peerID).deviceID) == delivery.originDeviceID,
              let convergenceCoordinator else { return }
        do {
            let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
            let covered = inboundProtectedBootstrapNoteIDsByPeerDeviceID[deviceID]?.contains(delivery.transfer.noteID) == true
            guard let acknowledgement = try await convergenceCoordinator.submitPinnedTextTransfer(delivery, allowsNewIncorporation: covered),
                  acknowledgement.matches(delivery) else { return }
            pinnedTextRevision &+= 1
            guard permitsPinnedTextTransfer(with: peerID) else { return }
            try sendTransportData(MultipeerSyncMessageCoding.encodePinnedTextTransferAcknowledgement(acknowledgement),
                                  [peerID], .reliable)
        } catch {
            legacyDeliveryError = "Unable to incorporate or confirm the complete pinned text transfer."
        }
    }

    private func receivePinnedTextTransferAcknowledgement(_ acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement,
                                                          from peerID: MCPeerID) {
        guard permitsPinnedTextTransfer(with: peerID),
              outstandingPinnedTextTransfers.isAwaitingAcknowledgement(acknowledgement.transferID,
                  forPeerDeviceID: MacSyncPeerIdentity(peerID: peerID).deviceID) else { return }
        _ = completePinnedTextTransfer(acknowledgement, from: peerID)
    }

    /// The peer's protected snapshot can prove it already holds a pending
    /// transfer; complete it exactly as its acknowledgement would.
    private func completePinnedTextTransfersRepresented(in snapshot: SyncPeerBootstrapSnapshot,
                                                        from peerID: MCPeerID) {
        guard snapshot.pinnedTextSchemaVersion != nil, permitsPinnedTextTransfer(with: peerID) else { return }
        do {
            while let delivery = try legacyOutboundOwner.representedPendingTransferDelivery(in: snapshot) {
                guard completePinnedTextTransfer(.init(delivery: delivery), from: peerID) else { return }
            }
        } catch {
            legacyDeliveryError = "Unable to record the complete pinned text transfer acknowledgement."
            scheduleLegacyRetry()
        }
    }

    @discardableResult
    private func completePinnedTextTransfer(_ acknowledgement: SyncConvergencePinnedTextTransferAcknowledgement,
                                            from peerID: MCPeerID) -> Bool {
        do {
            guard try legacyOutboundOwner.acknowledgeTransfer(acknowledgement) else { return false }
            outstandingPinnedTextTransfers.release(acknowledgement.transferID)
            legacyDeliveryError = nil
            cancelLegacyRetry()
            // The next head may have a different preimage. Never reuse the
            // completed group's frozen outbound bootstrap as the next baseline.
            let deviceID = MacSyncPeerIdentity(peerID: peerID).deviceID
            bootstrapRetryTasks.removeValue(forKey: deviceID)?.cancel()
            bootstrapStateByPeerDeviceID.removeValue(forKey: deviceID)
            Task { @MainActor [weak self] in
                guard let self, self.permitsPinnedTextTransfer(with: peerID) else { return }
                await self.beginBootstrap(to: peerID)
                self.flushLegacyPending()
            }
            return true
        } catch {
            legacyDeliveryError = "Unable to record the complete pinned text transfer acknowledgement."
            scheduleLegacyRetry()
            return false
        }
    }

    private func flushLegacyPending() {
        guard applicationSyncEnabled, networkingLifecycle != .stopped else { return }
        do {
            // Materialize deletion precedence even while offline; it is a durable
            // admission boundary, not a property of a successful network send.
            try legacyOutboundOwner.materializeTombstones()
            let notes = try legacyOutboundOwner.pendingNoteIDs()
            guard !notes.isEmpty else {
                legacyDeliveryError = nil
                cancelLegacyRetry()
                return
            }
            guard hasConnectedPeers else { cancelLegacyRetry(); return }
            let peers = connectedPeersProvider().filter { permitsCapturePeer($0) }
            guard !peers.isEmpty else { cancelLegacyRetry(); return }
            let pendingTransfers = try legacyOutboundOwner.pendingTransferNoteIDs()
            let protectedNotes = try legacyOutboundOwner.protectedTransferNoteIDs()
            let withheldNotes = try ordinaryWithheldNoteIDs(for: peers)
            var failed = false
            for noteID in notes {
                do {
                    // No fallback to individual marker or body messages, even
                    // when the connected peer cannot accept the whole transfer.
                    if try legacyOutboundOwner.pendingTransfer(noteID: noteID) != nil {
                        if peers.count == 1, let peer = peers.first {
                            try dispatchPinnedTextTransfer(noteID: noteID, to: peer)
                        }
                        continue
                    }
                    // A predecessor marker group may be needed before a pending
                    // transfer can become the head. Never expose even that group
                    // to an incompatible peer; after the final transfer, wait for
                    // acknowledged protected baseline coverage before ordinary sends.
                    if protectedNotes.contains(noteID) || pendingTransfers.contains(noteID) {
                        guard peers.count == 1, let peer = peers.first,
                              permitsPinnedTextTransfer(with: peer),
                              pendingTransfers.contains(noteID) || !withheldNotes.contains(noteID) else { continue }
                    }
                    let changes = try legacyOutboundOwner.prepareDispatch(noteID: noteID)
                    guard !changes.isEmpty else { continue }
                    let envelope = SyncEnvelope(senderDeviceID: legacyDeviceID, changes: changes)
                    let payload = try JSONEncoder().encode(envelope)
                    let data = try MultipeerSyncMessageCoding.encode(kind: .legacySyncEnvelope, payload: payload)
                    try sendTransportData(data, peers, .reliable)
                } catch { failed = true }
            }
            legacyDeliveryError = failed ? "Unable to deliver pending pinned text." : nil
            scheduleLegacyRetry()
        } catch {
            legacyDeliveryError = "Unable to prepare pending pinned text."
            scheduleLegacyRetry()
        }
    }

    private func receiveLegacyEnvelope(_ envelope: SyncEnvelope, from peerID: MCPeerID,
                                       currentSession: Bool) async {
        let peerDeviceID = UUID(uuidString: MacSyncPeerIdentity(peerID: peerID).deviceID)
        let senderDeviceID = UUID(uuidString: envelope.senderDeviceID)
        let admitted = currentSession && connectedPeersProvider().contains(peerID)
            && permitsCapturePeer(peerID) && peerDeviceID != nil && peerDeviceID == senderDeviceID
        var acknowledgedLocalWork = false
        if admitted && !envelope.acknowledgedChangeIDs.isEmpty {
            do {
                try legacyOutboundOwner.materializeTombstones()
                acknowledgedLocalWork = try legacyOutboundOwner.acknowledge(Set(envelope.acknowledgedChangeIDs)) > 0
                if acknowledgedLocalWork { legacyDeliveryError = nil; cancelLegacyRetry() }
            } catch {
                legacyDeliveryError = "Unable to record pinned text acknowledgement."
                scheduleLegacyRetry()
            }
        }
        defer { if acknowledgedLocalWork { flushLegacyPending() } }
        guard !envelope.changes.isEmpty else { return }
        do {
            if envelope.changes.contains(where: { $0.entityType == .marker }) {
                guard admitted else { return }
                try legacyOutboundOwner.materializeTombstones()
            }
            let result = try legacyReceiver.receive(envelope)
            // Refresh after the receiver's checked model/conflict/ledger boundary,
            // including a duplicate after an earlier acknowledgement send failure.
            let accepted = Set(result.acknowledgementIDs)
            if envelope.changes.contains(where: { $0.entityType == .marker && accepted.contains($0.id) }) {
                pinnedTextRevision &+= 1
            }
            let terminalChangeIDs = Set(
                result.applyResult.outcomes
                    .filter(\.shouldAcknowledge)
                    .map(\.changeID)
            )
            let didApplyFolder = envelope.changes.contains { change in
                terminalChangeIDs.contains(change.id)
                    && change.entityType == .collection
                    && change.operation != .delete
            }
            if didApplyFolder {
                await convergenceCoordinator?.resumePendingWork()
            }

            guard !result.acknowledgementIDs.isEmpty else { return }
            try sendLegacyAcknowledgement(ids: result.acknowledgementIDs, to: peerID)
            lastErrorMessage = nil
            lastSyncAt = Date()
        } catch {
            lastErrorMessage = "Unable to apply nearby legacy changes."
        }
    }

    private func sendLegacyAcknowledgement(ids: [UUID], to peerID: MCPeerID) throws {
        try legacyOutboundOwner.materializeTombstones()
        let acknowledgement = SyncEnvelope(
            senderDeviceID: legacyDeviceID,
            changes: [],
            acknowledgedChangeIDs: ids
        )
        let payload = try JSONEncoder().encode(acknowledgement)
        let data = try MultipeerSyncMessageCoding.encode(kind: .legacySyncEnvelope, payload: payload)
        try sendTransportData(data, [peerID], .reliable)
    }

    private func remember(_ peerID: MCPeerID) {
        let identity = MacSyncPeerIdentity(peerID: peerID)
        if !availablePeers.contains(where: { $0.deviceID == identity.deviceID }) {
            availablePeers.append(MacSyncDiscoveredPeer(peerID: peerID, deviceID: identity.deviceID, displayName: identity.displayName))
        }
    }

    private func displayName(for peerID: MCPeerID) -> String {
        MacSyncPeerIdentity(peerID: peerID).displayName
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
            .appendingPathComponent("mac-unsent-batch-queue.json")
    }

}

extension MacSyncBatchController: SyncConvergenceRemoteAcknowledgementRetaining {
    func retainCompletedRemoteBatchAcknowledgements(_ batchIDs: Set<SyncBatchID>) async {
        for batchID in batchIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let peerDeviceID = acknowledgementPeerByRemoteBatchID.removeValue(forKey: batchID) else {
                continue
            }
            enqueueBatchAcknowledgement(
                batchID: batchID,
                peerDeviceID: peerDeviceID
            )
        }
    }
}

extension MacSyncBatchController: MCSessionDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        transportDiagnostics.record("session.callback", session: session, peer: peerID, detail: "state=\(state.rawValue)")
        // Record transport order before any actor hop can reorder delivery.
        connectionLedger.recordState(state, for: peerID)
        Task { @MainActor in
            guard networkingLifecycle != .stopped else { return }
            guard session === self.session else {
                transportDiagnostics.record("session.staleCallbackIgnored", session: session, peer: peerID)
                return
            }
            if exclusivePeerCaptureMode &&
                (!permitsCapturePeer(peerID) ||
                    (state == .connected && !exclusiveCaptureSessionIsReady)) {
                lastErrorMessage = "Exclusive peer capture encountered an unexpected connection."
                stopNetworking()
                return
            }
            let identity = MacSyncPeerIdentity(peerID: peerID)
            if state == .connected || state == .notConnected {
                if pendingOutgoingInvitationByDeviceID[identity.deviceID] == peerID {
                    pendingOutgoingInvitationByDeviceID.removeValue(forKey: identity.deviceID)
                }
                if pendingIncomingInvitationByDeviceID[identity.deviceID] == peerID {
                    pendingIncomingInvitationByDeviceID.removeValue(forKey: identity.deviceID)
                }
            }
            MyRAMSyncBenchmarkTelemetry.shared.record(
                .peerConnectionState,
                peerDeviceID: identity.deviceID,
                outcome: state.benchmarkLabel
            )
            connectedPeers = session.connectedPeers.map { displayName(for: $0) }
            lastConnectionEvent = "\(state.syncDescription): \(displayName(for: peerID))"
            transportDiagnostics.record("session.state", session: session, peer: peerID, detail: "state=\(state.rawValue)")
            if state == .notConnected {
                if !hasConnectedPeers { cancelLegacyRetry() }
                if applicationSyncEnabled { handlePeerDisconnect(peerDeviceID: identity.deviceID) }
                if let pending = pendingReplacementInvitations[identity.deviceID],
                   pending.retiringPeerID == peerID,
                   !connectedPeersProvider().contains(where: {
                       MacSyncPeerIdentity(peerID: $0).deviceID == identity.deviceID
                   }) {
                    pendingReplacementInvitations.removeValue(forKey: identity.deviceID)
                    acceptInvitation(from: pending.peerID, context: pending.context, handler: pending.handler)
                }
            }

            if state == .connected, !applicationSyncEnabled {
                remember(peerID)
                return
            }

            if state == .connected {
                remember(peerID)
                flushBatchAcknowledgements(forPeerDeviceID: identity.deviceID)
                sendBootstrapCapabilityAnnouncement(to: peerID)
                await beginBootstrap(to: peerID)
                startBootstrapCapabilityResolution(for: peerID)
                await flushUnsentBatches()
                flushLegacyPending()
            }
        }
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        let receivedOn = connectionLedger.connection(for: peerID)
        Task { @MainActor in
            guard networkingLifecycle != .stopped else { return }
            guard !exclusivePeerCaptureMode ||
                    (exclusiveCaptureSessionIsReady && permitsCapturePeer(peerID)) else {
                return
            }
            transportDiagnostics.record("application.received", session: session, peer: peerID, detail: "bytes=\(data.count)")
            guard applicationSyncEnabled else { return }
            guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                  message.schemaVersion == MultipeerSyncMessageEnvelope.currentSchemaVersion else {
                return
            }

            switch message.kind {
            case .batchSync:
                guard let envelope = try? MultipeerSyncMessageCoding.decodeBatchPayload(
                    message.payload
                ) else { return }
                let identity = MacSyncPeerIdentity(peerID: peerID)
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
            case .legacySyncEnvelope:
                guard let envelope = try? JSONDecoder().decode(SyncEnvelope.self, from: message.payload) else { return }
                await receiveLegacyEnvelope(envelope, from: peerID, currentSession: session === self.session)
            case .batchAcknowledgement:
                guard let acknowledgement = try? JSONDecoder().decode(SyncBatchAcknowledgement.self, from: message.payload) else { return }
                await handleBatchAcknowledgement(acknowledgement, from: peerID)
            case .pinnedTextTransfer:
                guard session === self.session, permitsPinnedTextTransfer(with: peerID),
                      let delivery = try? MultipeerSyncMessageCoding.decodePinnedTextTransferPayload(message.payload) else { return }
                await receivePinnedTextTransfer(delivery, from: peerID)
            case .pinnedTextTransferAcknowledgement:
                guard session === self.session,
                      let acknowledgement = try? JSONDecoder().decode(SyncConvergencePinnedTextTransferAcknowledgement.self, from: message.payload) else { return }
                receivePinnedTextTransferAcknowledgement(acknowledgement, from: peerID)
            case .bootstrapCapability:
                guard let announcement = try? JSONDecoder().decode(
                    SyncPeerBootstrapCapabilityAnnouncement.self,
                    from: message.payload
                ) else { return }
                await handleBootstrapCapabilityAnnouncement(
                    announcement, from: peerID, connection: session === self.session ? receivedOn : nil)
            case .bootstrapSnapshot:
                guard let snapshot = try? MultipeerSyncMessageCoding.decodeLegacyBootstrapSnapshot(message.payload)
                else { return }
                await receiveBootstrapSnapshot(snapshot, from: peerID)
            case .protectedBootstrapSnapshot:
                guard session === self.session, permitsPinnedTextTransfer(with: peerID),
                      let snapshot = try? MultipeerSyncMessageCoding.decodeProtectedBootstrapSnapshot(message.payload)
                else { return }
                await receiveBootstrapSnapshot(snapshot, from: peerID)
            case .protectedBootstrapAcknowledgement:
                guard session === self.session, permitsPinnedTextTransfer(with: peerID),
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

            remember(peerID)
            lastConnectionEvent = "Received sync from \(displayName(for: peerID))"
        }
    }

    nonisolated func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    nonisolated func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    nonisolated func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

extension MacSyncBatchController {
    private func acceptInvitation(
        from peerID: MCPeerID, context: Data?, handler: (Bool, MCSession?) -> Void
    ) {
        guard permitsCapturePeer(peerID),
              !exclusivePeerCaptureMode || connectedPeersProvider().allSatisfy({
                  $0 == peerID
              }) else {
            handler(false, nil)
            return
        }
        let identity = MacSyncPeerIdentity(peerID: peerID)
        guard pendingIncomingInvitationByDeviceID[identity.deviceID] == nil else {
            handler(false, nil)
            return
        }
        pendingReplacementInvitations.removeValue(forKey: identity.deviceID)?.handler(false, nil)
        pendingIncomingInvitationByDeviceID[identity.deviceID] = peerID
        remember(peerID)
        lastConnectionEvent = "Invitation from \(displayName(for: peerID))"
        transportDiagnostics.record("invitation.incoming.accepted", session: session, peer: peerID, owner: advertiser, context: context)
        handler(true, session)
        transportDiagnostics.record("invitation.incoming.handlerReturned", session: session, peer: peerID, owner: advertiser, context: context)
    }
}

extension MacSyncBatchController: MCNearbyServiceAdvertiserDelegate {
    nonisolated func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        transportDiagnostics.record("invitation.incoming.callback", peer: peerID, owner: advertiser, context: context)
        Task { @MainActor in
            guard networkingLifecycle != .stopped,
                  permitsCapturePeer(peerID),
                  !exclusivePeerCaptureMode || connectedPeersProvider().allSatisfy({
                      $0 == peerID
                  }) else {
                invitationHandler(false, nil)
                return
            }
            let identity = MacSyncPeerIdentity(peerID: peerID)
            if let retiringPeer = connectedPeersProvider().first(where: {
                MacSyncPeerIdentity(peerID: $0).deviceID == identity.deviceID
            }) {
                let superseded = pendingReplacementInvitations.updateValue(
                    PendingReplacementInvitation(
                        peerID: peerID, context: context,
                        retiringPeerID: retiringPeer, handler: invitationHandler
                    ),
                    forKey: identity.deviceID
                )
                superseded?.handler(false, nil)
                transportDiagnostics.record("invitation.incoming.awaitingRetirement", session: session, peer: peerID)
                return
            }
            acceptInvitation(from: peerID, context: context, handler: invitationHandler)
        }
    }

    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        Task { @MainActor in
            guard networkingLifecycle != .stopped else { return }
            lastConnectionEvent = "Advertising failed"
            lastErrorMessage = error.localizedDescription
        }
    }
}

extension MacSyncBatchController: MCNearbyServiceBrowserDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        Task { @MainActor in
            guard networkingLifecycle != .stopped else { return }
            let identity = MacSyncPeerIdentity(peerID: peerID)
            let role = SyncBatchPeerCapabilityCodec.invitationRole(from: info)
            if role == .iosInitiator,
               let prior = availablePeers.first(where: { $0.deviceID == identity.deviceID }),
               prior.peerID != peerID {
                // A newer concrete incarnation cannot inherit the old role or Pair action.
                invitationRoleByPeerID.removeValue(forKey: prior.peerID)
                availablePeers.removeAll { $0.deviceID == identity.deviceID }
            }
            // Routing evidence is monotonic for this exact discovery incarnation.
            // Conflicting valid hints fail closed: iPhone initiation wins in either
            // order; absent/malformed data cannot restore Mac initiation. Loss or
            // replacement retires the hint, which never authorizes sync or trust.
            if let role, invitationRoleByPeerID[peerID] != .iosInitiator {
                invitationRoleByPeerID[peerID] = role
            }
            if peerCapabilityRegistry.isBootstrapCapabilityResolved(
                forPeerDeviceID: identity.deviceID
            ) {
                bootstrapCapabilityResolutionTasks.removeValue(forKey: identity.deviceID)?.cancel()
            }
            transportDiagnostics.record("discovery.found", session: session, peer: peerID)
            if applicationSyncEnabled, connectedPeersProvider().contains(peerID),
               (!exclusivePeerCaptureMode ||
                   (exclusiveCaptureSessionIsReady && permitsCapturePeer(peerID))) {
                if peerCapabilityRegistry.hasExplicitCurrentSessionBootstrapV1Support(
                    forPeerDeviceID: identity.deviceID
                ) {
                    await beginBootstrap(to: peerID)
                } else {
                    await flushUnsentBatches()
                }
            }
            remember(peerID)
            // Role changes for an already-present peer must also refresh the Mac button.
            availablePeers = availablePeers
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor in
            guard networkingLifecycle != .stopped else { return }
            let identity = MacSyncPeerIdentity(peerID: peerID)
            guard availablePeers.contains(where: {
                $0.deviceID == identity.deviceID && $0.peerID == peerID
            }) else { return }
            invitationRoleByPeerID.removeValue(forKey: peerID)
            availablePeers.removeAll { $0.deviceID == identity.deviceID }
            connectedPeers = session.connectedPeers.map { displayName(for: $0) }
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        Task { @MainActor in
            guard networkingLifecycle != .stopped else { return }
            lastConnectionEvent = "Browsing failed"
            lastErrorMessage = error.localizedDescription
        }
    }
}

private struct MacSyncPeerIdentity {
    let displayName: String
    let deviceID: String

    init(peerID: MCPeerID) {
        let parsed = SyncPeerDisplayName(peerID: peerID)
        displayName = parsed.displayName
        deviceID = parsed.deviceID
    }
}

private extension MCSessionState {
    var syncDescription: String {
        switch self {
        case .notConnected: "Not connected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        @unknown default: "Unknown"
        }
    }

    var benchmarkLabel: String {
        switch self {
        case .notConnected: "notConnected"
        case .connecting: "connecting"
        case .connected: "connected"
        @unknown default: "unknown"
        }
    }
}
#endif
