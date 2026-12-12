import Foundation
import MultipeerConnectivity

enum SyncStructuralMarkTransportSchemaVersion:
    Int,
    Codable,
    CaseIterable,
    Hashable,
    Sendable
{
    case v1 = 1
}

enum SyncStructuralMarkTransportCapability {
    static let isEnabled = true
}

/// This capability requires both complete transfer messages and atomic pinned-text
/// reconnect snapshots. Body-only bootstrap is not compatible: a peer receives a
/// transfer only after it explicitly advertises this schema in the current session
/// (see `permitsPinnedTextTransfer`), and protected notes are never exposed to
/// peers without it.
enum SyncPinnedTextTransferTransportCapability {
    static let schemaVersion = 1
    static let isEnabled = true
}

struct SyncBatchPeerCapability: Equatable, Sendable {
    let schemas: Set<SyncBatchEnvelopeSchemaVersion>

    init(schemas: Set<SyncBatchEnvelopeSchemaVersion>) throws {
        guard !schemas.isEmpty else {
            throw SyncBatchPeerCapabilityCodecError.emptyCapability
        }
        self.schemas = schemas
    }

    fileprivate init(uncheckedSchemas: Set<SyncBatchEnvelopeSchemaVersion>) {
        schemas = uncheckedSchemas
    }

    static let v1Only = SyncBatchPeerCapability(uncheckedSchemas: [.v1])
    static let v2Only = SyncBatchPeerCapability(uncheckedSchemas: [.v2])
    static let v1AndV2 = SyncBatchPeerCapability(uncheckedSchemas: [.v1, .v2])

    var supportsV1: Bool {
        schemas.contains(.v1)
    }

    var supportsV2: Bool {
        schemas.contains(.v2)
    }

}

/// The stable device identity carried in an MCPeerID display name
/// ("<name>|<device ID>"). Both platform peer identities parse it here.
struct SyncPeerDisplayName: Sendable {
    let displayName: String
    let deviceID: String

    init(peerID: MCPeerID) {
        let parts = peerID.displayName.split(separator: "|", maxSplits: 1).map(String.init)
        displayName = parts.first ?? peerID.displayName
        deviceID = parts.count > 1 ? parts[1] : peerID.displayName
    }
}

/// Identifies each stable device's live connection. The controllers reuse one
/// MCSession, and a relaunched peer may keep its archived MCPeerID or present a
/// new one, so neither object identifies a connection. MultipeerConnectivity
/// delivers a session's delegate callbacks serially in transport order: each
/// peer state change is recorded synchronously there, and each received message
/// captures the connection that was current when it arrived. A message, and any
/// capability it announced, is current only while that exact connection is the
/// device's live connection. A newer connection of the same device supersedes
/// an older one; the older one's late disconnect cannot end the newer.
final class SyncPeerConnectionLedger: @unchecked Sendable {
    struct Connection: Equatable, Sendable {
        fileprivate let generation: UInt64
    }

    private struct Entry {
        let peerID: MCPeerID
        let connection: Connection
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var entryByDeviceID: [String: Entry] = [:]

    /// Call synchronously from `session(_:peer:didChange:)`.
    func recordState(_ state: MCSessionState, for peerID: MCPeerID) {
        let deviceID = SyncPeerDisplayName(peerID: peerID).deviceID
        lock.lock(); defer { lock.unlock() }
        switch state {
        case .connected:
            generation &+= 1
            entryByDeviceID[deviceID] = Entry(peerID: peerID, connection: Connection(generation: generation))
        case .notConnected:
            if entryByDeviceID[deviceID]?.peerID == peerID {
                entryByDeviceID.removeValue(forKey: deviceID)
            }
        default:
            break
        }
    }

    /// Call synchronously from `session(_:didReceive:fromPeer:)`, and when deciding
    /// whether a previously captured connection is still the live one.
    func connection(for peerID: MCPeerID) -> Connection? {
        let deviceID = SyncPeerDisplayName(peerID: peerID).deviceID
        lock.lock(); defer { lock.unlock() }
        guard let entry = entryByDeviceID[deviceID], entry.peerID == peerID else { return nil }
        return entry.connection
    }

    func peerID(forPeerDeviceID peerDeviceID: String) -> MCPeerID? {
        lock.lock(); defer { lock.unlock() }
        return entryByDeviceID[peerDeviceID]?.peerID
    }

    func connection(forPeerDeviceID peerDeviceID: String) -> Connection? {
        lock.lock(); defer { lock.unlock() }
        return entryByDeviceID[peerDeviceID]?.connection
    }

    func isCurrent(_ connection: Connection?, for peerID: MCPeerID) -> Bool {
        guard let connection else { return false }
        return self.connection(for: peerID) == connection
    }

    func isCurrent(_ connection: Connection?, forPeerDeviceID peerDeviceID: String) -> Bool {
        guard let connection else { return false }
        return self.connection(forPeerDeviceID: peerDeviceID) == connection
    }
}

// A discovery hint for routing only. It is not peer authentication or authorization.
enum SyncBatchInvitationRole: String, Sendable {
    case iosInitiator = "ios-inviter-v1"
    case macResponder = "mac-responder-v1"
}

enum SyncBatchPeerCapabilityCodecError: Error, Equatable, Sendable {
    case emptyCapability
    case emptyToken
    case duplicateVersion(Int)
    case unsupportedVersion(Int)
    case nonCanonicalInteger(String)
    case nonAscendingVersions
    case malformedUTF8
}

enum SyncBatchPeerCapabilityCodec {
    static let invitationRoleDiscoveryInfoKey = "mpc-invitation-role"
    static let discoveryInfoKey = "batch-schemas"
    static let bootstrapDiscoveryInfoKey = "bootstrap-snapshot"
    static let bootstrapDiscoveryInfoValue = "1"
    static let structuralMarkDiscoveryInfoKey = "structural-mark-schema"
    static let structuralMarkDiscoveryInfoValue =
        String(SyncStructuralMarkTransportSchemaVersion.v1.rawValue)

    static var productionCapability: SyncBatchPeerCapability {
        SyncBatchAnchoredPayloadCapability.isEnabled ? .v1AndV2 : .v1Only
    }

    static var productionDiscoveryInfo: [String: String] {
        [
            discoveryInfoKey: encode(productionCapability),
            bootstrapDiscoveryInfoKey: bootstrapDiscoveryInfoValue,
            structuralMarkDiscoveryInfoKey: structuralMarkDiscoveryInfoValue
        ]
    }

    static func productionDiscoveryInfo(
        for invitationRole: SyncBatchInvitationRole
    ) -> [String: String] {
        var info = productionDiscoveryInfo
        info[invitationRoleDiscoveryInfoKey] = invitationRole.rawValue
        return info
    }

    static func invitationRole(from discoveryInfo: [String: String]?) -> SyncBatchInvitationRole? {
        guard let value = discoveryInfo?[invitationRoleDiscoveryInfoKey] else { return nil }
        return SyncBatchInvitationRole(rawValue: value)
    }

    static var productionInvitationContext: Data {
        Data(encode(productionCapability).utf8)
    }

    static func encode(_ capability: SyncBatchPeerCapability) -> String {
        capability.schemas
            .map(\.rawValue)
            .sorted()
            .map(String.init)
            .joined(separator: ",")
    }

    static func decode(_ rawValue: String) throws -> SyncBatchPeerCapability {
        guard !rawValue.isEmpty else {
            throw SyncBatchPeerCapabilityCodecError.emptyCapability
        }

        let tokens = rawValue.split(
            separator: ",",
            omittingEmptySubsequences: false
        )
        var schemas: Set<SyncBatchEnvelopeSchemaVersion> = []
        var previousRawValue: Int?

        for rawToken in tokens {
            let token = String(rawToken)
            guard !token.isEmpty else {
                throw SyncBatchPeerCapabilityCodecError.emptyToken
            }
            guard isCanonicalPositiveInteger(token),
                  let integerValue = Int(token) else {
                throw SyncBatchPeerCapabilityCodecError.nonCanonicalInteger(token)
            }
            guard let schema = SyncBatchEnvelopeSchemaVersion(
                rawValue: integerValue
            ) else {
                throw SyncBatchPeerCapabilityCodecError.unsupportedVersion(
                    integerValue
                )
            }

            if let previousRawValue {
                if integerValue == previousRawValue {
                    throw SyncBatchPeerCapabilityCodecError.duplicateVersion(
                        integerValue
                    )
                }
                if integerValue < previousRawValue {
                    throw SyncBatchPeerCapabilityCodecError.nonAscendingVersions
                }
            }

            guard schemas.insert(schema).inserted else {
                throw SyncBatchPeerCapabilityCodecError.duplicateVersion(
                    integerValue
                )
            }
            previousRawValue = integerValue
        }

        return try SyncBatchPeerCapability(schemas: schemas)
    }

    static func decodeInvitationContext(
        _ data: Data
    ) throws -> SyncBatchPeerCapability {
        guard let rawValue = String(data: data, encoding: .utf8) else {
            throw SyncBatchPeerCapabilityCodecError.malformedUTF8
        }
        return try decode(rawValue)
    }

    private static func isCanonicalPositiveInteger(_ value: String) -> Bool {
        let zero = UInt8(ascii: "0")
        let nine = UInt8(ascii: "9")
        guard let first = value.utf8.first,
              first != zero,
              value.utf8.allSatisfy({ $0 >= zero && $0 <= nine }) else {
            return false
        }
        return true
    }
}

/// Capabilities a peer announced on its live connection; the only authority for
/// batch schema, bootstrap, structural-mark and pinned-text paths. Discovery
/// info and invitation context are still advertised for routing and older
/// peers, but are never recorded here: the browser can report a relaunched
/// peer's cached record from an earlier process, and a retained value from an
/// earlier session describes that session's process. Evidence is bound to the
/// connection it arrived on and stops counting the moment that connection is no
/// longer the device's live one, before any disconnect cleanup runs.
struct SyncBatchPeerCapabilityRegistry: Sendable {
    enum BootstrapSessionEvidence: Equatable, Sendable {
        case fallbackUnsupported
        case v1Supported
    }

    private struct ConnectionEvidence: Sendable {
        let connection: SyncPeerConnectionLedger.Connection
        /// Nil when the connection did not announce before the fallback deadline.
        let announcement: SyncPeerBootstrapCapabilityAnnouncement?

        var bootstrap: BootstrapSessionEvidence { announcement == nil ? .fallbackUnsupported : .v1Supported }
        var batchCapability: SyncBatchPeerCapability { announcement?.batchCapability ?? .v1Only }
        var supportsStructuralMarkV1: Bool {
            announcement?.structuralMarkSchemaVersion == SyncStructuralMarkTransportSchemaVersion.v1.rawValue
        }
        var supportsPinnedTextTransfer: Bool {
            announcement?.pinnedTextTransferSchemaVersion == SyncPinnedTextTransferTransportCapability.schemaVersion
        }
    }

    private let connectionLedger: SyncPeerConnectionLedger
    private var evidenceByPeerDeviceID: [String: ConnectionEvidence] = [:]

    init(connectionLedger: SyncPeerConnectionLedger) {
        self.connectionLedger = connectionLedger
    }

    /// Records an announcement that arrived on `connection`. Returns false, and
    /// records nothing, unless that connection is the device's live one.
    @discardableResult
    mutating func recordCurrentConnectionAnnouncement(
        _ announcement: SyncPeerBootstrapCapabilityAnnouncement,
        forPeerDeviceID peerDeviceID: String,
        connection: SyncPeerConnectionLedger.Connection
    ) -> Bool {
        guard announcement.version == SyncPeerBootstrapCapabilityAnnouncement.currentVersion,
              connectionLedger.isCurrent(connection, forPeerDeviceID: peerDeviceID) else { return false }
        evidenceByPeerDeviceID[peerDeviceID] = ConnectionEvidence(connection: connection, announcement: announcement)
        return true
    }

    /// The live connection did not announce in time: treat it as a v1-only peer
    /// without bootstrap until it announces.
    mutating func recordBootstrapSessionFallbackUnsupported(
        forPeerDeviceID peerDeviceID: String
    ) {
        guard let connection = connectionLedger.connection(forPeerDeviceID: peerDeviceID),
              liveEvidence(forPeerDeviceID: peerDeviceID) == nil else { return }
        evidenceByPeerDeviceID[peerDeviceID] = ConnectionEvidence(connection: connection, announcement: nil)
    }

    /// Disconnect cleanup can run after a reconnect's announcement was recorded;
    /// it removes only evidence whose connection has ended.
    mutating func clearEndedConnectionEvidence(forPeerDeviceID peerDeviceID: String) {
        guard liveEvidence(forPeerDeviceID: peerDeviceID) == nil else { return }
        evidenceByPeerDeviceID.removeValue(forKey: peerDeviceID)
    }

    /// What the device's live connection announced, if it has.
    func currentConnectionAnnouncement(
        forPeerDeviceID peerDeviceID: String
    ) -> SyncPeerBootstrapCapabilityAnnouncement? {
        liveEvidence(forPeerDeviceID: peerDeviceID)?.announcement
    }

    /// The batch schemas the live connection announced; v1 only otherwise.
    func effectiveCapability(forPeerDeviceID peerDeviceID: String) -> SyncBatchPeerCapability {
        liveEvidence(forPeerDeviceID: peerDeviceID)?.batchCapability ?? .v1Only
    }

    func hasExplicitCurrentSessionV2Support(forPeerDeviceID peerDeviceID: String) -> Bool {
        liveEvidence(forPeerDeviceID: peerDeviceID)?.batchCapability.supportsV2 == true
    }

    func hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID peerDeviceID: String) -> Bool {
        liveEvidence(forPeerDeviceID: peerDeviceID)?.supportsStructuralMarkV1 == true
    }

    func hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID peerDeviceID: String) -> Bool {
        liveEvidence(forPeerDeviceID: peerDeviceID)?.bootstrap == .v1Supported
    }

    func isBootstrapCapabilityResolved(forPeerDeviceID peerDeviceID: String) -> Bool {
        liveEvidence(forPeerDeviceID: peerDeviceID) != nil
    }

    func hasCurrentSessionPinnedTextTransferSupport(forPeerDeviceID peerDeviceID: String) -> Bool {
        liveEvidence(forPeerDeviceID: peerDeviceID)?.supportsPinnedTextTransfer == true
    }

    /// Reuse the existing single-peer anchored/mark policy.
    func permitsPinnedTextTransfer(
        forPeerDeviceID peerDeviceID: String,
        connectedPeerDeviceIDs: [String],
        activationEnabled: Bool
    ) -> Bool {
        activationEnabled && SyncBatchAnchoredPayloadCapability.isEnabled
            && SyncStructuralMarkTransportCapability.isEnabled
            && connectedPeerDeviceIDs == [peerDeviceID]
            && UUID(uuidString: peerDeviceID) != nil
            && hasCurrentSessionPinnedTextTransferSupport(forPeerDeviceID: peerDeviceID)
            && hasExplicitCurrentSessionV2Support(forPeerDeviceID: peerDeviceID)
            && hasExplicitCurrentSessionStructuralMarkSupport(forPeerDeviceID: peerDeviceID)
            && hasExplicitCurrentSessionBootstrapV1Support(forPeerDeviceID: peerDeviceID)
    }

    private func liveEvidence(forPeerDeviceID peerDeviceID: String) -> ConnectionEvidence? {
        guard let evidence = evidenceByPeerDeviceID[peerDeviceID],
              connectionLedger.isCurrent(evidence.connection, forPeerDeviceID: peerDeviceID) else { return nil }
        return evidence
    }
}
