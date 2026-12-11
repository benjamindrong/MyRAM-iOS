import AnchoredSequenceCore
import Combine
import MultipeerConnectivity
import NearbySyncCore
import SwiftData
import XCTest
@testable import MyRAM

@MainActor
final class MyRAMSyncControllerTests: XCTestCase {
    func testManualPairRejectsDisappearedIncarnationWithoutChangingState() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        let peerID = MCPeerID(displayName: "Remote|\(UUID().uuidString)")
        controller.browser(browser, foundPeer: peerID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.first?.peerID == peerID }
        let captured = try XCTUnwrap(controller.availablePeers.first)
        controller.browser(browser, lostPeer: peerID)
        await waitUntil { controller.availablePeers.isEmpty }
        let before = controller.lastConnectionEvent
        controller.invite(captured)
        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
        XCTAssertEqual(controller.lastConnectionEvent, before)
    }

    func testManualPairRejectsReplacedIncarnationWithoutConsumingCurrentAttempt() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        let oldID = MCPeerID(displayName: "Remote|\(UUID().uuidString)")
        let newID = MCPeerID(displayName: oldID.displayName)
        controller.browser(browser, foundPeer: oldID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.first?.peerID == oldID }
        let captured = try XCTUnwrap(controller.availablePeers.first)
        controller.browser(browser, foundPeer: newID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.first?.peerID == newID }
        let current = try XCTUnwrap(controller.availablePeers.first)
        let before = controller.lastConnectionEvent
        controller.invite(captured)
        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
        XCTAssertEqual(controller.lastConnectionEvent, before)
        controller.invite(current)
        XCTAssertEqual(transport.invitedPeerIDs, [newID])
    }

    func testManualPairRejectsMismatchedDeviceIdentityWithoutConsumingCurrentAttempt() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        let peerID = MCPeerID(displayName: "Remote|\(UUID().uuidString)")
        controller.browser(browser, foundPeer: peerID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.first?.peerID == peerID }
        let current = try XCTUnwrap(controller.availablePeers.first)
        let before = controller.lastConnectionEvent
        controller.invite(MyRAMDiscoveredPeer(peerID: peerID, deviceID: "wrong-device", displayName: "Remote", isTrusted: false))
        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
        XCTAssertEqual(controller.lastConnectionEvent, before)
        controller.invite(current)
        XCTAssertEqual(transport.invitedPeerIDs, [peerID])
    }

    func testUpdatedMacReverseInvitationIsRejectedBeforeTrustOrTransportAdmission() async throws {
        let peer = MCPeerID(displayName: "Mac|22800000-0000-0000-0000-000000000801")
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let local = MCPeerID(displayName: "iPhone|22800000-0000-0000-0000-000000000802")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        controller.browser(
            browser, foundPeer: peer,
            withDiscoveryInfo: SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .macResponder)
        )
        await waitUntil { controller.availablePeers.contains(where: { $0.peerID == peer }) }
        let advertiser = MCNearbyServiceAdvertiser(
            peer: local, discoveryInfo: nil, serviceType: "myram-verify"
        )
        var accepted: Bool?
        controller.advertiser(
            advertiser, didReceiveInvitationFromPeer: peer, withContext: nil
        ) { allowed, _ in
            accepted = allowed
        }
        await waitUntil { accepted != nil }
        XCTAssertEqual(accepted, false)
        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
    }

    func testMacResponderRoleSurvivesRepeatedDiscoveryWithoutHint() async throws {
        try await assertMacResponderRoleSurvivesRepeatedDiscovery(nil)
    }

    func testMacResponderRoleSurvivesRepeatedDiscoveryWithMalformedHint() async throws {
        try await assertMacResponderRoleSurvivesRepeatedDiscovery([
            SyncBatchPeerCapabilityCodec.invitationRoleDiscoveryInfoKey: "unsupported"
        ])
    }

    func testMacResponderRoleWinsConflictingValidHintsInEitherOrder() async throws {
        let initiatorHint = SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(
            for: .iosInitiator
        )
        try await assertMacResponderRoleSurvivesRepeatedDiscovery(initiatorHint)
        try await assertMacResponderRoleSurvivesRepeatedDiscovery(
            initiatorHint, initiallyAdvertisesIPhoneRole: true
        )
    }

    private func assertMacResponderRoleSurvivesRepeatedDiscovery(
        _ repeatedInfo: [String: String]?,
        initiallyAdvertisesIPhoneRole: Bool = false
    ) async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let deviceID = UUID().uuidString
        let peer = MCPeerID(displayName: "Mac|\(deviceID)")
        let local = MCPeerID(displayName: "iPhone|local")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        let advertiser = MCNearbyServiceAdvertiser(
            peer: local, discoveryInfo: nil, serviceType: "myram-verify"
        )

        func observeDiscovery(_ info: [String: String]?) async {
            let published = expectation(description: "Discovery consumed")
            let subscription = controller.$availablePeers.dropFirst().sink { _ in
                published.fulfill()
            }
            controller.browser(browser, foundPeer: peer, withDiscoveryInfo: info)
            await fulfillment(of: [published], timeout: 2)
            subscription.cancel()
        }

        if initiallyAdvertisesIPhoneRole {
            await observeDiscovery(
                SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .iosInitiator)
            )
        }
        await observeDiscovery(
            SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .macResponder)
        )
        await observeDiscovery(repeatedInfo)
        XCTAssertEqual(controller.availablePeers.first?.peerID, peer)

        var accepted: Bool?
        controller.advertiser(
            advertiser, didReceiveInvitationFromPeer: peer, withContext: nil
        ) { allowed, _ in
            accepted = allowed
        }
        await waitUntil { accepted != nil }
        XCTAssertEqual(accepted, false, "Updated Mac must remain responder after repeated discovery")
        XCTAssertFalse(
            UserDefaultsTrustedPeerStore(key: "myram.sync.trustedPeers").contains(peerID: deviceID),
            "Rejected routing hint must not establish trust"
        )
        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
    }

    func testMacResponderRoleRetiresWithLostIncarnationAndPreservesLegacyIncomingInvitation() async throws {
        let trustKey = "myram.sync.trustedPeers"
        let defaults = UserDefaults.standard
        let oldTrust = defaults.object(forKey: trustKey)
        defer {
            if let oldTrust { defaults.set(oldTrust, forKey: trustKey) }
            else { defaults.removeObject(forKey: trustKey) }
        }

        let deviceID = UUID().uuidString
        let oldPeer = MCPeerID(displayName: "Mac|\(deviceID)")
        let replacement = MCPeerID(displayName: oldPeer.displayName)
        XCTAssertNotEqual(oldPeer, replacement)
        let local = MCPeerID(displayName: "iPhone|local")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        let advertiser = MCNearbyServiceAdvertiser(
            peer: local, discoveryInfo: nil, serviceType: "myram-verify"
        )
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)

        controller.browser(
            browser, foundPeer: oldPeer,
            withDiscoveryInfo: SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .macResponder)
        )
        await waitUntil { controller.availablePeers.first?.peerID == oldPeer }
        controller.browser(browser, lostPeer: oldPeer)
        await waitUntil { controller.availablePeers.isEmpty }
        controller.browser(browser, foundPeer: replacement, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.first?.peerID == replacement }

        var accepted: Bool?
        controller.advertiser(
            advertiser, didReceiveInvitationFromPeer: replacement, withContext: nil
        ) { allowed, _ in
            accepted = allowed
        }
        await waitUntil { accepted != nil }
        XCTAssertEqual(accepted, true, "Legacy replacement has no inherited Mac responder role")
        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
    }

    func testRediscoveryResumesBoundedRetryWhenTerminalFollowsDiscoveryLoss() async throws {
        try await assertRediscoveryRetainsRetryBudget(terminalBeforeLoss: false)
    }

    func testRediscoveryResumesBoundedRetryWhenDiscoveryLossFollowsTerminal() async throws {
        try await assertRediscoveryRetainsRetryBudget(terminalBeforeLoss: true)
    }

    private func assertRediscoveryRetainsRetryBudget(terminalBeforeLoss: Bool) async throws {
        let key = "myram.sync.trustedPeers"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }

        let deviceID = UUID().uuidString
        UserDefaultsTrustedPeerStore(key: key).trust(
            TrustedPeer(id: deviceID, displayName: "Remote")
        )
        let remote = MCPeerID(displayName: "Remote|\(deviceID)")
        let browser = MCNearbyServiceBrowser(
            peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify"
        )
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        var uptime: TimeInterval = 100
        // The existing scheduler injection allows exact, timer-free control of
        // queued and canceled retries; discovery never supplies a new budget.
        var sleepers: [(delay: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
        var completedRetryDelays: [UInt64] = []
        defer {
            for sleeper in sleepers {
                sleeper.continuation.resume(throwing: CancellationError())
            }
        }
        controller.configureReconnectSchedulerForTesting(
            clock: { uptime },
            sleeper: { delay in
                try await withCheckedThrowingContinuation { continuation in
                    sleepers.append((delay, continuation))
                }
            }
        )

        controller.browser(browser, foundPeer: remote, withDiscoveryInfo: nil)
        await waitUntil { transport.invitedPeerIDs.count == 1 }
        XCTAssertEqual(transport.invitedPeerIDs, [remote])

        for completedAttempt in 1...3 {
            if terminalBeforeLoss {
                controller.session(
                    controller.retainedSessionForInvitationTests,
                    peer: remote, didChange: .notConnected
                )
                if completedAttempt < 3 {
                    await waitUntil { sleepers.count == 1 }
                    XCTAssertEqual(sleepers.count, 1)
                    guard sleepers.count == 1 else { return }
                } else {
                    await waitUntil { controller.lastConnectionEvent.hasPrefix("Not connected:") }
                }
                controller.browser(browser, lostPeer: remote)
                await waitUntil { controller.availablePeers.isEmpty }
                if completedAttempt < 3 {
                    sleepers.removeFirst().continuation.resume(throwing: CancellationError())
                }
            } else {
                controller.browser(browser, lostPeer: remote)
                await waitUntil { controller.availablePeers.isEmpty }
                controller.session(
                    controller.retainedSessionForInvitationTests,
                    peer: remote, didChange: .notConnected
                )
                await waitUntil { controller.lastConnectionEvent.hasPrefix("Not connected:") }
            }

            controller.browser(browser, foundPeer: remote, withDiscoveryInfo: nil)
            await waitUntil { controller.availablePeers.first?.peerID == remote }

            if completedAttempt < 3 {
                await waitUntil { sleepers.count == 1 }
                XCTAssertEqual(sleepers.count, 1)
                guard sleepers.count == 1 else { return }
                let sleeper = sleepers.removeFirst()
                XCTAssertGreaterThanOrEqual(sleeper.delay, 13_000_000_000)
                completedRetryDelays.append(sleeper.delay)
                uptime += TimeInterval(sleeper.delay) / 1_000_000_000
                sleeper.continuation.resume(returning: ())
                await waitUntil { transport.invitedPeerIDs.count == completedAttempt + 1 }
                XCTAssertEqual(transport.invitedPeerIDs.count, completedAttempt + 1)
                guard transport.invitedPeerIDs.count == completedAttempt + 1 else { return }
                XCTAssertEqual(completedRetryDelays.count, completedAttempt)
            } else {
                await waitUntil { controller.lastConnectionEvent == "Found Remote" }
                await Task.yield()
                XCTAssertEqual(transport.invitedPeerIDs.count, 3)
                XCTAssertTrue(sleepers.isEmpty, "Exhausted retry budget must not schedule a fourth attempt")
                XCTAssertEqual(completedRetryDelays.count, 2)
            }
        }
    }

    func testTrustedIPhoneReconnectHasThreeAttemptCeilingAndTerminalOnlyRelease() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        var uptime: TimeInterval = 100
        var observedDelays: [UInt64] = []
        controller.configureReconnectSchedulerForTesting(
            clock: { uptime },
            sleeper: { nanoseconds in
                observedDelays.append(nanoseconds)
                uptime += Double(nanoseconds) / 1_000_000_000
            }
        )
        let peer = MyRAMDiscoveredPeer(
            peerID: Self.remotePeerID,
            deviceID: "remote-device",
            displayName: "Remote",
            isTrusted: true
        )
        controller.scheduleReconnectForTesting(to: peer, delayNanoseconds: 0)
        await waitUntil { transport.invitedPeerIDs.count == 1 }
        for expectedCount in [2, 3] {
            controller.session(
                controller.retainedSessionForInvitationTests,
                peer: Self.remotePeerID, didChange: .notConnected
            )
            await waitUntil { transport.invitedPeerIDs.count == expectedCount }
        }
        controller.session(
            controller.retainedSessionForInvitationTests,
            peer: Self.remotePeerID, didChange: .notConnected
        )
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(transport.invitedPeerIDs.count, 3)
        XCTAssertEqual(observedDelays.count, 2)
        XCTAssertTrue(observedDelays.allSatisfy { $0 >= 13_000_000_000 })
        controller.scheduleReconnectForTesting(to: peer, delayNanoseconds: 0)
        await Task.yield()
        XCTAssertEqual(transport.invitedPeerIDs.count, 3)
    }

    func testTimeoutWithoutTerminalCannotStartAnyDuplicateIPhoneInvite() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        var uptime: TimeInterval = 100
        controller.configureReconnectSchedulerForTesting(
            clock: { uptime },
            sleeper: { nanoseconds in uptime += Double(nanoseconds) / 1_000_000_000 }
        )
        let peer = MyRAMDiscoveredPeer(
            peerID: Self.remotePeerID,
            deviceID: "remote-device",
            displayName: "Remote",
            isTrusted: true
        )
        let browser = MCNearbyServiceBrowser(
            peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify"
        )
        controller.browser(browser, foundPeer: peer.peerID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.contains { $0.peerID == peer.peerID } }
        controller.invite(peer)
        XCTAssertEqual(transport.invitedPeerIDs, [Self.remotePeerID])
        uptime += 120 // MPC invite timeout alone is not a session terminal callback.
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("invitation_indeterminate_count=1"))
        controller.invite(peer)
        controller.scheduleReconnectForTesting(to: peer, delayNanoseconds: 0)
        await Task.yield()
        XCTAssertEqual(transport.invitedPeerIDs, [Self.remotePeerID])
    }

    func testStaleSessionCannotRetireCurrentIPhoneInvitation() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let peer = MyRAMDiscoveredPeer(
            peerID: Self.remotePeerID,
            deviceID: "remote-device",
            displayName: "Remote",
            isTrusted: true
        )
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        controller.browser(browser, foundPeer: peer.peerID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.contains { $0.peerID == peer.peerID } }
        controller.invite(peer)
        let stale = MCSession(
            peer: MCPeerID(displayName: "stale"),
            securityIdentity: nil, encryptionPreference: .required
        )
        controller.session(stale, peer: Self.remotePeerID, didChange: .notConnected)
        await Task.yield()
        controller.invite(peer)
        XCTAssertEqual(transport.invitedPeerIDs, [Self.remotePeerID])
    }

    func testMYR238DeferredNetworkingDoesNotClaimDiscoveryStarted() throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        XCTAssertEqual(controller.lastConnectionEvent, "Networking has not started")
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("networking_started=false"))
        XCTAssertTrue(controller.readOnlySyncDiagnostics.contains("available_peer_count=0"))
        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
    }

    func testMYR233ReplacementInvitationWaitsForOutstandingAttemptToFinish() throws {
        var tracker = TrustedPeerReconnectTracker()
        let oldPeer = MCPeerID(displayName: "Remote|same-device")
        let newPeer = MCPeerID(displayName: "Remote|same-device")
        let oldAttempt = try XCTUnwrap(tracker.beginConnecting(to: "same-device", incarnation: oldPeer))
        XCTAssertNil(tracker.beginConnecting(to: "same-device", incarnation: newPeer))
        XCTAssertTrue(tracker.finishConnecting(oldAttempt))
        XCTAssertNotNil(tracker.beginConnecting(to: "same-device", incarnation: newPeer))
        XCTAssertFalse(tracker.finishConnecting(oldAttempt))
        XCTAssertTrue(tracker.isConnecting(to: "same-device"))
    }

    func testMYR233ReplacementDiscoveryWaitsForTerminalCallbackBeforeInviting() async throws {
        let key = "myram.sync.trustedPeers"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        let deviceID = UUID().uuidString
        UserDefaultsTrustedPeerStore(key: key).trust(TrustedPeer(id: deviceID, displayName: "Remote"))
        let oldPeer = MCPeerID(displayName: "Remote|\(deviceID)")
        let newPeer = MCPeerID(displayName: "Remote|\(deviceID)")
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        var uptime: TimeInterval = 100
        controller.configureReconnectSchedulerForTesting(
            clock: { uptime },
            sleeper: { nanoseconds in uptime += Double(nanoseconds) / 1_000_000_000 }
        )
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        controller.browser(browser, foundPeer: oldPeer, withDiscoveryInfo: nil)
        await waitUntil { transport.invitedPeerIDs == [oldPeer] }
        controller.browser(browser, lostPeer: oldPeer)
        controller.browser(browser, foundPeer: newPeer, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.map(\.peerID) == [newPeer] }
        controller.invite(MyRAMDiscoveredPeer(peerID: newPeer, deviceID: deviceID, displayName: "Remote", isTrusted: true))
        XCTAssertEqual(transport.invitedPeerIDs, [oldPeer])
        let session = controller.retainedSessionForInvitationTests
        controller.session(session, peer: oldPeer, didChange: .notConnected)
        await waitUntil { transport.invitedPeerIDs == [oldPeer, newPeer] }
        XCTAssertEqual(transport.invitedPeerIDs, [oldPeer, newPeer])
        controller.session(session, peer: oldPeer, didChange: .notConnected)
        await Task.yield()
        controller.invite(MyRAMDiscoveredPeer(peerID: newPeer, deviceID: deviceID, displayName: "Remote", isTrusted: true))
        XCTAssertEqual(transport.invitedPeerIDs, [oldPeer, newPeer])
    }

    func testMYR233SuspendedDiscoveryCannotInviteOrRestoreRetiredPeer() async throws {
        let key = "myram.sync.trustedPeers"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        let deviceID = UUID().uuidString
        UserDefaultsTrustedPeerStore(key: key).trust(TrustedPeer(id: deviceID, displayName: "Remote"))
        let oldPeer = MCPeerID(displayName: "Remote|\(deviceID)")
        let currentPeer = MCPeerID(displayName: "Remote|\(deviceID)")
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        transport.suspendConnectedPeerLookups = true
        let controller = try makeController(transport: transport)
        let local = MCPeerID(displayName: "Local")
        let browser = MCNearbyServiceBrowser(peer: local, serviceType: "myram-verify")
        controller.browser(browser, foundPeer: oldPeer, withDiscoveryInfo: nil)
        await waitUntil { transport.suspendedConnectedPeerLookupCount == 1 }
        controller.browser(browser, foundPeer: currentPeer, withDiscoveryInfo: nil)
        await waitUntil { transport.suspendedConnectedPeerLookupCount == 2 }
        XCTAssertEqual(transport.suspendedConnectedPeerLookupCount, 2)
        transport.resumeConnectedPeerLookup(at: 1)
        await waitUntil { transport.invitedPeerIDs == [currentPeer] }
        transport.resumeConnectedPeerLookup(at: 0)
        await Task.yield()
        XCTAssertEqual(controller.availablePeers.map(\.peerID), [currentPeer])
        XCTAssertEqual(transport.invitedPeerIDs, [currentPeer])
        let currentEvent = controller.lastConnectionEvent
        controller.browser(browser, lostPeer: oldPeer)
        let session = controller.retainedSessionForInvitationTests
        controller.session(session, peer: oldPeer, didChange: .notConnected)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(controller.lastConnectionEvent, currentEvent)
        controller.invite(MyRAMDiscoveredPeer(peerID: currentPeer, deviceID: deviceID, displayName: "Remote", isTrusted: true))
        XCTAssertEqual(controller.availablePeers.map(\.peerID), [currentPeer])
        XCTAssertEqual(transport.invitedPeerIDs, [currentPeer])
    }

    func testMYR227RegisteredVerificationServiceRequiresExactIdentity() throws {
        let registrations = MyRAMSyncRuntimeConfiguration.verificationServicesByBundleID
        XCTAssertEqual(registrations["com.northsignalstudio.myram.myr227.verification"], "myr227-sync")
        let valid = try MyRAMSyncRuntimeConfiguration(
            bundleIdentifier: "com.northsignalstudio.myram.myr227.verification",
            bonjourServices: ["_myr227-sync._tcp"], transportOnlyValue: nil
        )
        XCTAssertTrue(valid.applicationSyncEnabled)
        XCTAssertTrue(valid.recordsTransportDiagnostics)
        XCTAssertEqual(valid.verificationServiceType, "myr227-sync")
        XCTAssertThrowsError(try MyRAMSyncRuntimeConfiguration(
            bundleIdentifier: "com.northsignalstudio.myram.myr227.verification",
            bonjourServices: ["_myram-verify._tcp"], transportOnlyValue: nil
        ))
        XCTAssertThrowsError(try MyRAMSyncRuntimeConfiguration(
            bundleIdentifier: "com.northsignalstudio.myram.verification",
            bonjourServices: ["_myr227-sync._tcp"], transportOnlyValue: nil
        ))
    }

    func testMYR371TransportOnlyProfileUsesAnExactIsolatedBonjourIdentity() throws {
        for bundleID in [
            "com.northsignalstudio.myram.myr371.transport.verification",
            "com.northsignalstudio.myram.mac.myr371.transport.verification"
        ] {
            let isolated = try MyRAMSyncRuntimeConfiguration(
                bundleIdentifier: bundleID,
                bonjourServices: ["_myr371-ice._tcp"],
                transportOnlyValue: true
            )
            XCTAssertFalse(isolated.applicationSyncEnabled)
            XCTAssertTrue(isolated.recordsTransportDiagnostics)
            XCTAssertEqual(isolated.verificationServiceType, "myr371-ice")
            XCTAssertThrowsError(try MyRAMSyncRuntimeConfiguration(
                bundleIdentifier: bundleID,
                bonjourServices: ["_myr371-ice._tcp"],
                transportOnlyValue: nil
            ))
            XCTAssertThrowsError(try MyRAMSyncRuntimeConfiguration(
                bundleIdentifier: bundleID,
                bonjourServices: ["_myr371-ice._tcp"],
                transportOnlyValue: false
            ))
            XCTAssertThrowsError(try MyRAMSyncRuntimeConfiguration(
                bundleIdentifier: bundleID,
                bonjourServices: ["_myram-sync._tcp"],
                transportOnlyValue: true
            ))
            XCTAssertThrowsError(try MyRAMSyncRuntimeConfiguration(
                bundleIdentifier: bundleID,
                bonjourServices: ["_myram-verify._tcp"],
                transportOnlyValue: true
            ))
        }
        XCTAssertThrowsError(try MyRAMSyncRuntimeConfiguration(
            bundleIdentifier: "com.northsignalstudio.myram",
            bonjourServices: ["_myr371-ice._tcp"],
            transportOnlyValue: true
        ))
    }

    func testMYR233TransportOnlyRetainsDiscoveryAndRejectsSyncWithoutMutatingQueues() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bundlePath = directory.appendingPathComponent("Diagnostic.bundle")
        try FileManager.default.createDirectory(at: bundlePath, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.northsignalstudio.myram.verification",
            "NSBonjourServices": ["_myram-verify._tcp"],
            MyRAMSyncRuntimeConfiguration.transportOnlyKey: true
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundlePath.appendingPathComponent("Info.plist"))
        let batch = makeBatch(idSuffix: 23390)
        let queueURL = directory.appendingPathComponent("unsent.json")
        try FileBackedSyncBatchQueue(fileURL: queueURL).enqueueDurably(batch)
        let original = try Data(contentsOf: queueURL)
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = MyRAMSyncController(
            unsentBatchQueueFileURL: queueURL,
            pendingChangesFileURL: directory.appendingPathComponent("legacy.json"),
            startsNetworking: false,
            configurationBundle: try XCTUnwrap(Bundle(path: bundlePath.path)), transport: transport
        )
        XCTAssertFalse(controller.applicationSyncEnabled)
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        controller.browser(browser, foundPeer: Self.remotePeerID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.contains { $0.peerID == Self.remotePeerID } }
        XCTAssertTrue(controller.availablePeers.contains { $0.peerID == Self.remotePeerID })
        controller.invite(MyRAMDiscoveredPeer(peerID: Self.remotePeerID, deviceID: "remote-device", displayName: "Remote", isTrusted: true))
        XCTAssertEqual(transport.invitedPeerIDs, [Self.remotePeerID])
        var bootstrapPrepared = false
        controller.onPrepareLocalOwnershipForBootstrap = { bootstrapPrepared = true; return .ready }
        var incomingCaptured = false
        controller.onDurablyCaptureIncomingBatch = { _ in incomingCaptured = true; return true }
        var incomingApplied = false
        controller.onChangesReceived = { _ in incomingApplied = true; return [] }
        let session = controller.retainedSessionForInvitationTests
        controller.session(session, peer: Self.remotePeerID, didChange: .connected)
        controller.session(session, didReceive: try MultipeerSyncMessageCoding.encodeBatch(batch), fromPeer: Self.remotePeerID)
        await waitUntil { controller.lastConnectionEvent.hasPrefix("Connected:") }
        await controller.beginBootstrapForTesting(to: Self.remotePeerID)
        controller.recordLocalChange(entityType: .item, entityID: UUID().uuidString, payload: Data(), updatedAt: .now)
        controller.flushAllOutboundWork()
        do {
            try await controller.acceptLocalBatch(batch)
            XCTFail("Suppressed admission must not report success")
        } catch {
            XCTAssertTrue(error is MyRAMSyncRuntimeConfiguration.AdmissionError)
        }
        let container = try makeContainer()
        let viewModel = NotesViewModel(context: container.mainContext, syncController: controller,
                                      pendingIncomingBatchQueueFileURL: directory.appendingPathComponent("incoming.json"),
                                      pendingLocalConvergenceBatchQueueFileURL: directory.appendingPathComponent("local.json"))
        viewModel.resumePendingConvergencePresentationIfNeeded()
        await Task.yield()
        let legacy = await controller.legacyQueueSnapshot()
        XCTAssertTrue(legacy.pendingChanges.isEmpty)
        XCTAssertFalse(bootstrapPrepared)
        XCTAssertFalse(incomingCaptured)
        XCTAssertFalse(incomingApplied)
        XCTAssertTrue(transport.sentData.isEmpty)
        XCTAssertEqual(try Data(contentsOf: queueURL), original)
    }

    func testBootstrapPresentationRefreshPublishesSelectedMountedEditorReload() throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let container = try makeContainer()
        let context = container.mainContext
        let note = Note(title: "Selected", content: "before bootstrap")
        context.insert(note)
        try context.save()
        let viewModel = NotesViewModel(
            context: context,
            syncController: controller,
            pendingIncomingBatchQueueFileURL: temporaryQueueFileURL(),
            pendingLocalConvergenceBatchQueueFileURL: temporaryQueueFileURL(),
            resumesPendingConvergenceOnInit: false
        )
        viewModel.selectNote(note)
        viewModel.registerActiveEditor(noteID: note.id)
        defer { viewModel.unregisterActiveEditor(noteID: note.id) }

        note.content = "after bootstrap"
        try context.save()
        controller.onBootstrapPresentationRefresh?()

        XCTAssertEqual(viewModel.currentNote?.id, note.id)
        XCTAssertEqual(viewModel.currentNote?.content, "after bootstrap")
        XCTAssertEqual(viewModel.activeEditorSyncUpdate?.noteID, note.id)
        XCTAssertEqual(
            viewModel.activeEditorSyncUpdate?.disposition,
            .reload(.unsupportedIntegratedChange)
        )
    }

    func testBootstrapPresentationRefreshWithoutMountedEditorRemainsListOnly() throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let container = try makeContainer()
        let context = container.mainContext
        let note = Note(title: "Selected", content: "before bootstrap")
        context.insert(note)
        try context.save()
        let viewModel = NotesViewModel(
            context: context,
            syncController: controller,
            pendingIncomingBatchQueueFileURL: temporaryQueueFileURL(),
            pendingLocalConvergenceBatchQueueFileURL: temporaryQueueFileURL(),
            resumesPendingConvergenceOnInit: false
        )
        viewModel.selectNote(note)

        note.content = "after bootstrap"
        try context.save()
        controller.onBootstrapPresentationRefresh?()

        XCTAssertEqual(viewModel.currentNote?.content, "after bootstrap")
        XCTAssertNil(viewModel.activeEditorSyncUpdate)
    }

    func testFailedConnectionRetryInvitesStillDiscoveredTrustedPeer() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let peer = MyRAMDiscoveredPeer(
            peerID: Self.remotePeerID,
            deviceID: "remote-device",
            displayName: "Remote",
            isTrusted: true
        )

        controller.scheduleReconnectForTesting(to: peer, delayNanoseconds: 0)

        await waitUntil { transport.invitedPeerIDs == [Self.remotePeerID] }
        XCTAssertEqual(controller.lastConnectionEvent, "Inviting Remote")
    }

    func testFailedConnectionRetryDoesNotInvitePeerThatReconnectedDuringBackoff() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let peer = MyRAMDiscoveredPeer(
            peerID: Self.remotePeerID,
            deviceID: "remote-device",
            displayName: "Remote",
            isTrusted: true
        )

        controller.scheduleReconnectForTesting(to: peer, delayNanoseconds: 20_000_000)
        transport.connectedPeers = [Self.remotePeerID]
        try await Task.sleep(for: .milliseconds(40))

        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
        XCTAssertEqual(controller.lastConnectionEvent, "Connected: Remote")
    }

    func testNotConnectedCallbackSchedulesAnotherAttemptForVisibleTrustedPeer() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let peer = MyRAMDiscoveredPeer(
            peerID: Self.remotePeerID,
            deviceID: "remote-device",
            displayName: "Remote",
            isTrusted: true
        )
        let session = controller.retainedSessionForInvitationTests

        var uptime: TimeInterval = 100
        controller.configureReconnectSchedulerForTesting(
            clock: { uptime },
            sleeper: { nanoseconds in uptime += Double(nanoseconds) / 1_000_000_000 }
        )
        controller.scheduleReconnectForTesting(to: peer, delayNanoseconds: 0)
        await waitUntil { transport.invitedPeerIDs.count == 1 }
        controller.session(session, peer: Self.remotePeerID, didChange: .notConnected)
        await waitUntil { transport.invitedPeerIDs.count == 2 }

        XCTAssertEqual(transport.invitedPeerIDs, [Self.remotePeerID, Self.remotePeerID])
    }

    func testInviteDoesNotStartAnotherAttemptForConnectedPeer() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        let peer = MyRAMDiscoveredPeer(
            peerID: Self.remotePeerID,
            deviceID: "remote-device",
            displayName: "Remote",
            isTrusted: true
        )

        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "Local"), serviceType: "myram-verify")
        controller.browser(browser, foundPeer: peer.peerID, withDiscoveryInfo: nil)
        await waitUntil { controller.availablePeers.contains { $0.peerID == peer.peerID } }
        controller.invite(peer)

        XCTAssertTrue(transport.invitedPeerIDs.isEmpty)
        XCTAssertEqual(controller.lastConnectionEvent, "Connected: Remote")
    }

    func testRecordedChangeIsSentAsLegacyEnvelopeOnManualFlush() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)

        controller.recordLocalChange(
            entityType: .item,
            entityID: "note-1",
            payload: Data("payload".utf8),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        await waitUntil { controller.pendingChangeCount == 1 }

        controller.flushPendingChanges()
        await waitUntil { !transport.sentLegacyEnvelopes.isEmpty }

        let envelope = try XCTUnwrap(transport.sentLegacyEnvelopes.first)
        XCTAssertEqual(envelope.changes.map(\.entityID), ["note-1"])
    }

    func testAcknowledgementRemovesPendingChangeAndRefreshesAggregateStatus() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)

        controller.recordLocalChange(
            entityType: .item,
            entityID: "note-1",
            payload: Data("payload".utf8),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        await waitUntil { controller.pendingChangeCount == 1 }
        controller.flushPendingChanges()
        await waitUntil { !transport.sentLegacyEnvelopes.isEmpty }
        let sentChangeID = try XCTUnwrap(transport.sentLegacyEnvelopes.first?.changes.first?.id)

        await deliverLegacyEnvelope(
            to: controller,
            SyncEnvelope(senderDeviceID: "remote-device", changes: [], acknowledgedChangeIDs: [sentChangeID])
        )
        await waitUntil { controller.pendingChangeCount == 0 }

        XCTAssertEqual(controller.pendingSyncStatus.legacyChanges, 0)
        XCTAssertEqual(controller.pendingSyncStatus.totalOutboundItems, 0)
    }

    func testAckOnlyEnvelopeDoesNotTriggerReplyAcknowledgement() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)

        await deliverLegacyEnvelope(
            to: controller,
            SyncEnvelope(senderDeviceID: "remote-device", changes: [], acknowledgedChangeIDs: [UUID()])
        )
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty, "an acknowledgement-only envelope must not be answered with another acknowledgement")
    }

    func testIncomingContentChangeTriggersAcknowledgementReply() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        var receivedChangeIDs: [UUID] = []
        controller.onChangesReceived = { changes in
            receivedChangeIDs.append(contentsOf: changes.map(\.id))
            return changes.map { LegacyIncomingChangeResult(changeID: $0.id, disposition: .applied) }
        }

        let incomingChange = makeChange(entityID: "remote-note", originDeviceID: "remote-device")
        await deliverLegacyEnvelope(
            to: controller,
            SyncEnvelope(senderDeviceID: "remote-device", changes: [incomingChange])
        )
        await waitUntil { !transport.sentLegacyEnvelopes.isEmpty }

        XCTAssertEqual(receivedChangeIDs, [incomingChange.id])
        let ack = try XCTUnwrap(transport.sentLegacyEnvelopes.first)
        XCTAssertTrue(ack.changes.isEmpty)
        XCTAssertEqual(ack.acknowledgedChangeIDs, [incomingChange.id])
    }

    func testRetryRequiredLegacyCandidateIsNotAcknowledgedOrMarkedHandledAndRedelivers() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        let incomingChange = makeChange(entityID: "remote-note", originDeviceID: "remote-device")
        var deliveryCount = 0
        controller.onChangesReceived = { changes in
            deliveryCount += changes.count
            return changes.map {
                LegacyIncomingChangeResult(
                    changeID: $0.id,
                    disposition: deliveryCount < 3 ? .retryRequired : .applied
                )
            }
        }

        let envelope = SyncEnvelope(senderDeviceID: "remote-device", changes: [incomingChange])
        await deliverLegacyEnvelope(to: controller, envelope)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(deliveryCount, 1)
        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty)

        await deliverLegacyEnvelope(to: controller, envelope)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(deliveryCount, 2)
        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty)

        await deliverLegacyEnvelope(to: controller, envelope)
        await waitUntil { transport.sentLegacyEnvelopes.count == 1 }
        XCTAssertEqual(deliveryCount, 3)
        XCTAssertEqual(transport.sentLegacyEnvelopes.last?.acknowledgedChangeIDs, [incomingChange.id])

        transport.removeAllSentLegacyEnvelopes()
        await deliverLegacyEnvelope(to: controller, envelope)
        await waitUntil { transport.sentLegacyEnvelopes.count == 1 }
        XCTAssertEqual(deliveryCount, 3, "engine-proven duplicates must not re-enter the app callback")
        XCTAssertEqual(transport.sentLegacyEnvelopes.last?.acknowledgedChangeIDs, [incomingChange.id])
    }

    func testPartialLegacyEnvelopeAcknowledgesOnlyAppliedCandidate() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        let appliedChange = makeChange(entityID: "remote-note-1", originDeviceID: "remote-device")
        let retryChange = makeChange(entityID: "remote-note-2", originDeviceID: "remote-device")
        var receivedBatches: [[UUID]] = []
        controller.onChangesReceived = { changes in
            receivedBatches.append(changes.map(\.id))
            return changes.map {
                LegacyIncomingChangeResult(
                    changeID: $0.id,
                    disposition: $0.id == appliedChange.id ? .applied : .retryRequired
                )
            }
        }

        await deliverLegacyEnvelope(
            to: controller,
            SyncEnvelope(senderDeviceID: "remote-device", changes: [appliedChange, retryChange])
        )
        await waitUntil { transport.sentLegacyEnvelopes.count == 1 }

        XCTAssertEqual(transport.sentLegacyEnvelopes.last?.acknowledgedChangeIDs, [appliedChange.id])
        XCTAssertEqual(receivedBatches.map(Set.init), [Set([appliedChange.id, retryChange.id])])

        transport.removeAllSentLegacyEnvelopes()
        controller.onChangesReceived = { changes in
            receivedBatches.append(changes.map(\.id))
            return changes.map { LegacyIncomingChangeResult(changeID: $0.id, disposition: .applied) }
        }
        await deliverLegacyEnvelope(
            to: controller,
            SyncEnvelope(senderDeviceID: "remote-device", changes: [appliedChange, retryChange])
        )
        await waitUntil { transport.sentLegacyEnvelopes.count == 1 }

        XCTAssertEqual(
            receivedBatches.map(Set.init),
            [Set([appliedChange.id, retryChange.id]), Set([retryChange.id])]
        )
        XCTAssertEqual(Set(transport.sentLegacyEnvelopes.last?.acknowledgedChangeIDs ?? []), Set([appliedChange.id, retryChange.id]))
    }

    func testUnknownLegacyDispositionResultFailsClosed() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        let incomingChange = makeChange(entityID: "remote-note", originDeviceID: "remote-device")
        var deliveryCount = 0
        controller.onChangesReceived = { _ in
            deliveryCount += 1
            return [LegacyIncomingChangeResult(changeID: UUID(), disposition: .applied)]
        }

        let envelope = SyncEnvelope(senderDeviceID: "remote-device", changes: [incomingChange])
        await deliverLegacyEnvelope(to: controller, envelope)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(deliveryCount, 1)
        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty)

        await deliverLegacyEnvelope(to: controller, envelope)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(deliveryCount, 2)
        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty)
    }

    func testHandledCommitFailurePreventsLegacyAcknowledgement() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let blockedDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: false)
        try Data().write(to: blockedDirectoryURL)
        let controller = try makeController(
            pendingChangesFileURL: blockedDirectoryURL.appendingPathComponent("sync-pending-changes.json"),
            transport: transport
        )
        controller.onChangesReceived = { changes in
            changes.map { LegacyIncomingChangeResult(changeID: $0.id, disposition: .applied) }
        }

        await deliverLegacyEnvelope(
            to: controller,
            SyncEnvelope(senderDeviceID: "remote-device", changes: [makeChange(entityID: "remote-note", originDeviceID: "remote-device")])
        )
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty)
        XCTAssertEqual(controller.lastErrorMessage, "Unable to confirm nearby sync.")
    }

    func test101DistinctTargetsDrainAcrossTwoAcknowledgementCyclesWithoutManualSync() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)

        for index in 0..<101 {
            controller.recordLocalChange(
                entityType: .item,
                entityID: "note-\(index)",
                payload: Data("payload".utf8),
                updatedAt: Date(timeIntervalSince1970: TimeInterval(index))
            )
        }
        await waitUntil { controller.pendingChangeCount == 101 }

        controller.flushPendingChanges()
        await waitUntil { transport.sentLegacyEnvelopes.count == 1 }

        let firstEnvelope = try XCTUnwrap(transport.sentLegacyEnvelopes.first)
        XCTAssertEqual(firstEnvelope.changes.count, 100, "the first page must stay within SyncEngine's 100-change limit")

        await deliverLegacyEnvelope(
            to: controller,
            SyncEnvelope(
                senderDeviceID: "remote-device",
                changes: [],
                acknowledgedChangeIDs: firstEnvelope.changes.map(\.id)
            )
        )
        await waitUntil { transport.sentLegacyEnvelopes.count == 2 }

        let secondEnvelope = try XCTUnwrap(transport.sentLegacyEnvelopes.last)
        XCTAssertEqual(secondEnvelope.changes.count, 1, "the remaining single change must drain automatically")

        let allSentIDs = Set(firstEnvelope.changes.map(\.entityID) + secondEnvelope.changes.map(\.entityID))
        XCTAssertEqual(allSentIDs, Set((0..<101).map { "note-\($0)" }))

        await deliverLegacyEnvelope(
            to: controller,
            SyncEnvelope(
                senderDeviceID: "remote-device",
                changes: [],
                acknowledgedChangeIDs: secondEnvelope.changes.map(\.id)
            )
        )
        await waitUntil { controller.pendingChangeCount == 0 }
    }

    func testReconnectFlushesQueuedLegacyChange() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)

        controller.recordLocalChange(
            entityType: .item,
            entityID: "note-1",
            payload: Data("payload".utf8),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        await waitUntil { controller.pendingChangeCount == 1 }
        controller.flushPendingChanges()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty, "nothing should send while no peer is connected")

        transport.connectedPeers = [Self.remotePeerID]
        let dummySession = controller.retainedSessionForInvitationTests
        controller.session(dummySession, peer: Self.remotePeerID, didChange: .connected)

        await waitUntil { !transport.sentLegacyEnvelopes.isEmpty }
        XCTAssertEqual(transport.sentLegacyEnvelopes.first?.changes.map(\.entityID), ["note-1"])
    }

    func testLegacyFlushRequestedDuringActiveSendRunsFollowUpWithoutOverlap() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        transport.suspendLegacySends = true
        let controller = try makeController(transport: transport)

        controller.recordLocalChange(
            entityType: .item,
            entityID: "note-1",
            payload: Data("payload-1".utf8),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        await waitUntil { controller.pendingChangeCount == 1 }
        controller.flushPendingChanges()
        await waitUntil { transport.hasSuspendedLegacySend }

        controller.recordLocalChange(
            entityType: .item,
            entityID: "note-2",
            payload: Data("payload-2".utf8),
            updatedAt: Date(timeIntervalSince1970: 2)
        )
        await waitUntil { controller.pendingChangeCount == 2 }
        controller.flushPendingChanges()

        XCTAssertEqual(transport.maximumConcurrentLegacySends, 1)

        transport.suspendLegacySends = false
        transport.resumeNextLegacySend()
        await waitUntil { transport.sentLegacyEnvelopes.count == 2 }

        XCTAssertEqual(transport.maximumConcurrentLegacySends, 1)
        XCTAssertTrue(
            transport.sentLegacyEnvelopes.last?.changes.contains(where: { $0.entityID == "note-2" }) == true,
            "the request remembered during the active send should produce a follow-up envelope"
        )
    }

    func testRecoverySuspendedBatchRequestFlushesOnceOnResume() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "remote-device")
        let batch = makeBatch(idSuffix: 199)

        controller.suspendOutboundForRecovery()
        try await controller.acceptLocalBatch(batch)

        XCTAssertTrue(transport.sentBatchEnvelopes.isEmpty)
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 1)

        controller.resumeOutboundAfterRecovery()
        await waitUntil { transport.sentBatchEnvelopes.count == 1 }

        XCTAssertEqual(transport.sentBatchEnvelopes.map(\.batch), [batch])
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 1)

        await deliverBatchAcknowledgement(to: controller, batchID: batch.id)
        await waitUntil { controller.pendingSyncStatus.unsentBatches == 0 }
    }

    func testManualSyncFlushesUnsentBatchQueue() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "remote-device")
        let batch = makeBatch(idSuffix: 201)

        try await controller.acceptLocalBatch(batch)
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [batch])
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 1)

        transport.connectedPeers = [Self.remotePeerID]
        controller.flushPendingChanges()

        await waitUntil { !transport.sentBatchEnvelopes.isEmpty }
        XCTAssertEqual(transport.sentBatchEnvelopes.map(\.batch), [batch])
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [batch])
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 1)

        await deliverBatchAcknowledgement(to: controller, batchID: batch.id)
        await waitUntil { controller.unsentBatchQueueSnapshot().pendingBatches.isEmpty }
        await waitUntil { controller.pendingSyncStatus.unsentBatches == 0 }
    }

    func testDisconnectedAcceptLocalBatchRefreshesUnsentStatusBeforeReturning() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        let batch = makeBatch(idSuffix: 204)

        try await controller.acceptLocalBatch(batch)

        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 1)
        XCTAssertEqual(controller.pendingSyncStatus.totalOutboundItems, 1)
    }

    func testRecoverySuspendedAcceptLocalBatchThrowsWhenDurableEnqueueFails() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        let batch = makeBatch(idSuffix: 202)

        controller.suspendOutboundForRecovery()
        controller.injectUnsentBatchPersistenceFailureForNextWrite()

        do {
            try await controller.acceptLocalBatch(batch)
            XCTFail("Expected durable enqueue failure to propagate")
        } catch {
            XCTAssertEqual(error as? FileBackedSyncBatchQueue.QueueError, .persistenceFailed)
        }

        XCTAssertTrue(controller.unsentBatchQueueSnapshot().pendingBatches.isEmpty)
        XCTAssertTrue(
            controller.pendingSyncStatus.healthIssues.contains {
                $0.domain == .unsentBatches
            },
            "unsent queue persistence failures should surface in aggregate status immediately"
        )
    }

    func testSentBatchIsNotRemovedFromQueueWithoutAcknowledgement() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "remote-device")
        let batch = makeBatch(idSuffix: 203)

        try await controller.acceptLocalBatch(batch)

        XCTAssertEqual(transport.sentBatchEnvelopes.map(\.batch), [batch])
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [batch])
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 1)
    }

    func testAcknowledgementRemovesOnlyMatchingBatchFromUnsentQueue() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        let firstBatch = makeBatch(idSuffix: 206)
        let secondBatch = makeBatch(idSuffix: 207)

        try await controller.acceptLocalBatch(firstBatch)
        try await controller.acceptLocalBatch(secondBatch)
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 2)

        await deliverBatchAcknowledgement(to: controller, batchID: firstBatch.id)

        await waitUntil { controller.pendingSyncStatus.unsentBatches == 1 }
        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [secondBatch])
    }

    func testMYR223BatchAcknowledgementWakesRetainedLegacyWork() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "remote-device")

        controller.recordLocalChange(
            entityType: .marker,
            entityID: "imported-pin",
            payload: Data("payload".utf8),
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        await waitUntil { controller.pendingSyncStatus.legacyChanges == 1 }
        controller.flushPendingChanges()
        await waitUntil { transport.sentLegacyEnvelopes.count == 1 }
        transport.removeAllSentLegacyEnvelopes()

        let batch = makeBatch(idSuffix: 223301)
        try await controller.acceptLocalBatch(batch)
        await waitUntil { controller.pendingSyncStatus.unsentBatches == 1 }

        await deliverBatchAcknowledgement(to: controller, batchID: batch.id)

        await waitUntil { transport.sentLegacyEnvelopes.count == 1 }
        XCTAssertEqual(
            transport.sentLegacyEnvelopes.first?.changes.map(\.entityID),
            ["imported-pin"]
        )
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 0)
        XCTAssertEqual(controller.pendingSyncStatus.legacyChanges, 1)
    }

    func testMYR223BatchAcknowledgementDoesNotFlushWhenLegacyQueueIsEmpty() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "remote-device")
        let batch = makeBatch(idSuffix: 223302)

        try await controller.acceptLocalBatch(batch)
        await deliverBatchAcknowledgement(to: controller, batchID: batch.id)
        await waitUntil { controller.pendingSyncStatus.unsentBatches == 0 }
        try await Task.sleep(for: .milliseconds(25))

        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty)
    }

    func testIncomingBatchSyncSendsAcknowledgementWhenDurablyCaptured() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        controller.onDurablyCaptureIncomingBatch = { _ in true }
        let batch = makeBatch(idSuffix: 208)

        await deliverBatchSync(to: controller, batch)

        await waitUntil { !transport.sentBatchAcknowledgements.isEmpty }
        XCTAssertEqual(transport.sentBatchAcknowledgements, [SyncBatchAcknowledgement(batchID: batch.id)])
        XCTAssertEqual(controller.lastSyncAt, batch.createdAt)
    }

    func testIncomingBatchSyncSuppressesAcknowledgementAndLastSyncForDeferredDisposition() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        controller.onDurablyCaptureIncomingBatch = { _ in true }
        controller.onBatchReceived = { _ in .acknowledgementDeferred }
        let batch = makeBatch(idSuffix: 219)

        await deliverBatchSync(to: controller, batch)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(transport.sentBatchAcknowledgements.isEmpty)
        XCTAssertNil(controller.lastSyncAt)
    }

    func testIncomingBatchPipelineSerializesConvergenceAndAcknowledgesQueuedBatchWithoutRedelivery() async throws {
        let senderTransport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let sender = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: senderTransport
        )
        sender.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "remote-device")
        let receiverTransport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let receiver = try makeController(transport: receiverTransport)
        let receiverContainer = try makeContainer()
        let receiverContext = receiverContainer.mainContext
        let noteA = Note(title: "Drain holder", content: "A0")
        noteA.id = UUID(uuidString: "17800000-0000-0000-0000-000000000221")!
        let noteB = Note(title: "FIFO target", content: "B0")
        noteB.id = UUID(uuidString: "17800000-0000-0000-0000-000000000222")!
        receiverContext.insert(noteA)
        receiverContext.insert(noteB)
        try receiverContext.save()
        let receiverIncomingURL = temporaryQueueFileURL()
        let viewModel = NotesViewModel(
            context: receiverContext,
            syncController: receiver,
            pendingIncomingBatchQueueFileURL: receiverIncomingURL,
            pendingLocalConvergenceBatchQueueFileURL: temporaryQueueFileURL(),
            resumesPendingConvergenceOnInit: false
        )
        viewModel.selectNote(noteA)
        viewModel.registerActiveEditor(noteID: noteA.id)
        defer { viewModel.unregisterActiveEditor(noteID: noteA.id) }

        let batchA = makeBodyInsertBatch(
            idSuffix: 221,
            noteID: noteA.id,
            base: "A0",
            inserted: "-hold"
        )
        let batchB = makeBodyInsertBatch(
            idSuffix: 222,
            noteID: noteB.id,
            base: "B0",
            inserted: "-once"
        )
        let realReceive = receiver.onBatchReceived
        var batchBDispositions: [SyncConvergenceRemoteBatchDisposition] = []
        receiver.onBatchReceived = { batch in
            let disposition = await realReceive?(batch) ?? .acknowledgementPermitted
            if batch.id == batchB.id {
                batchBDispositions.append(disposition)
            }
            return disposition
        }

        await deliverBatchSync(to: receiver, batchA)
        await waitUntil { viewModel.activeEditorSyncUpdate?.noteID == noteA.id }
        let pendingPresentation = try XCTUnwrap(viewModel.activeEditorSyncUpdate)
        XCTAssertEqual(noteA.content, "A0-hold")

        try await sender.acceptLocalBatch(batchB)
        await waitUntil { senderTransport.sentBatchEnvelopes.count == 1 }
        let batchBData = try XCTUnwrap(senderTransport.sentData.last)
        await deliverRawData(batchBData, to: receiver)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(batchBDispositions.isEmpty)
        XCTAssertTrue(receiverTransport.sentBatchAcknowledgements.allSatisfy { $0.batchID != batchB.id })
        XCTAssertEqual(sender.unsentBatchQueueSnapshot().pendingBatches, [batchB])
        XCTAssertFalse(FileBackedSyncBatchQueue(fileURL: receiverIncomingURL).contains(batchB.id))
        XCTAssertEqual(noteB.content, "B0")

        viewModel.acknowledgeActiveEditorSyncUpdate(
            id: pendingPresentation.id,
            noteID: noteA.id,
            result: .verifiedComplete
        )

        await waitUntil { batchBDispositions == [.acknowledgementPermitted] }
        await waitUntil { noteB.content == "B0-once" }
        await waitUntil {
            receiverTransport.sentBatchAcknowledgements.contains { $0.batchID == batchB.id }
        }

        XCTAssertEqual(senderTransport.sentBatchEnvelopes.map(\.batch), [batchB])
        let acknowledgementData = try XCTUnwrap(
            receiverTransport.sentData.first { data in
                guard let message = try? MultipeerSyncMessageCoding.decodeMessage(from: data),
                      message.kind == .batchAcknowledgement,
                      let acknowledgement = try? JSONDecoder().decode(
                        SyncBatchAcknowledgement.self,
                        from: message.payload
                      ) else {
                    return false
                }
                return acknowledgement.batchID == batchB.id
            }
        )
        await deliverRawData(acknowledgementData, to: sender)
        await waitUntil { sender.unsentBatchQueueSnapshot().pendingBatches.isEmpty }

        XCTAssertEqual(
            receiverTransport.sentBatchAcknowledgements.filter { $0.batchID == batchB.id }.count,
            1
        )
        XCTAssertEqual(noteB.content, "B0-once")
        XCTAssertEqual(receiver.lastSyncAt, batchB.createdAt)
    }

    func testMYR225RetainedThreeTitleBatchResumesAfterStartupRecoveryWithoutRedelivery() async throws {
        let incomingURL = temporaryQueueFileURL()
        let senderURL = temporaryQueueFileURL()
        let container = try makeContainer()
        let context = container.mainContext
        let note = Note(title: "ANOTHER NEW TITLE", content: "Unchanged")
        context.insert(note)
        try context.save()
        let origin = try XCTUnwrap(UUID(uuidString: "09B6DC06-B415-4288-BE56-71D5F719AC3F"))
        let createdAt = Date(timeIntervalSinceReferenceDate: 816715027.461508)
        let titles = ["ANOTHER NEW [TITLE", "ANOTHER NEW [MacTITLE", "ANOTHER NEW [Mac] TITLE"]
        let modifiedTimes = [816715027.461508, 816715028.711543, 816715029.798204]
        let batch = SyncBatch(
            id: try XCTUnwrap(UUID(uuidString: "527E25AB-87D4-45DB-9504-FDB2A2329BA3")),
            originDeviceID: origin,
            createdAt: createdAt,
            batchSequence: 52,
            changes: titles.enumerated().map { index, title in
                .noteTitleChanged(.init(noteID: note.id, title: title,
                                        modifiedAt: Date(timeIntervalSinceReferenceDate: modifiedTimes[index])))
            }
        )
        let senderTransport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let sender = try makeController(unsentBatchQueueFileURL: senderURL, transport: senderTransport)
        sender.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "remote-device")
        try await sender.acceptLocalBatch(batch)
        await waitUntil { senderTransport.sentBatchEnvelopes.count == 1 }

        let originPeer = MCPeerID(displayName: "Mac|\(origin.uuidString)")
        let encoded = try XCTUnwrap(senderTransport.sentData.last)
        do {
            let transport = FakeMyRAMSyncTransport(connectedPeers: [originPeer])
            let receiver = try makeController(transport: transport)
            let model = NotesViewModel(
                context: context, syncController: receiver,
                pendingIncomingBatchQueueFileURL: incomingURL,
                pendingLocalConvergenceBatchQueueFileURL: temporaryQueueFileURL(),
                defersModelInitializationUntilMigration: true
            )
            receiver.session(receiver.retainedSessionForInvitationTests, didReceive: encoded, fromPeer: originPeer)
            await waitUntil { receiver.readOnlySyncDiagnostics.contains("incoming_convergence=startupRecoveryPending") }
            XCTAssertTrue(receiver.readOnlySyncDiagnostics.contains("pending_incoming_durable_count=1"))
            XCTAssertEqual(FileBackedSyncBatchQueue(fileURL: incomingURL).pendingBatches, [batch])
            XCTAssertEqual(note.title, "ANOTHER NEW TITLE")
            XCTAssertTrue(transport.sentBatchAcknowledgements.isEmpty)
            withExtendedLifetime(model) {}
        }

        let transport = FakeMyRAMSyncTransport(connectedPeers: [originPeer])
        let receiver = try makeController(transport: transport)
        let model = NotesViewModel(
            context: context, syncController: receiver,
            pendingIncomingBatchQueueFileURL: incomingURL,
            pendingLocalConvergenceBatchQueueFileURL: temporaryQueueFileURL(),
            defersModelInitializationUntilMigration: true
        )
        model.completeStartupInitializationAfterMigration()
        model.completeStartupSyncRecovery()
        model.resumePendingConvergencePresentationIfNeeded()
        await waitUntil { transport.sentBatchAcknowledgements.count == 1 }
        XCTAssertEqual(transport.sentBatchAcknowledgements, [.init(batchID: batch.id)])
        XCTAssertEqual(note.title, titles.last)
        XCTAssertEqual(note.content, "Unchanged")
        XCTAssertTrue(FileBackedSyncBatchQueue(fileURL: incomingURL).isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<IncorporatedBatchOperationIdentity>())
            .filter { $0.batchID == batch.id }.map(\.operationIndex).sorted(), [0, 1, 2])

        await deliverRawData(try XCTUnwrap(transport.sentData.last), to: sender)
        await waitUntil { sender.unsentBatchQueueSnapshot().pendingBatches.isEmpty }
        XCTAssertTrue(FileBackedSyncBatchQueue(fileURL: senderURL).isEmpty)

        receiver.session(receiver.retainedSessionForInvitationTests, didReceive: encoded, fromPeer: originPeer)
        await waitUntil { transport.sentBatchAcknowledgements.count == 2 }
        XCTAssertEqual(transport.sentBatchAcknowledgements, [.init(batchID: batch.id), .init(batchID: batch.id)])
        XCTAssertEqual(try context.fetch(FetchDescriptor<IncorporatedBatchOperationIdentity>())
            .filter { $0.batchID == batch.id }.map(\.operationIndex).sorted(), [0, 1, 2])
        XCTAssertEqual(note.title, titles.last)
        XCTAssertEqual(senderTransport.sentBatchEnvelopes.map(\.batch), [batch])
        withExtendedLifetime(model) {}
    }

    func testIncomingBatchSyncSuppressesAcknowledgementForRecoverableAnchorlessCompatibilityRejection() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        controller.onDurablyCaptureIncomingBatch = { _ in true }
        controller.onBatchReceived = { _ in .recoverableAnchorlessCompatibilityRejection }
        let batch = makeBatch(idSuffix: 218)

        await deliverBatchSync(to: controller, batch)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(transport.sentBatchAcknowledgements.isEmpty)
        XCTAssertNil(
            controller.lastSyncAt,
            "recoverably rejected incoming work is not successfully synchronized"
        )
    }

    func testIncomingBatchSyncDoesNotAcknowledgeWhenNotDurablyCaptured() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        controller.onDurablyCaptureIncomingBatch = { _ in false }
        let batch = makeBatch(idSuffix: 209)

        await deliverBatchSync(to: controller, batch)
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(transport.sentBatchAcknowledgements.isEmpty)
    }

    func testOuterSchemaZeroRejectsBatchBeforeControllerSideEffects() async throws {
        try await assertInvalidOuterBatchSchemaRejected(
            schemaVersion: 0,
            peerDeviceID: "outer-schema-zero",
            batchIDSuffix: 210
        )
    }

    func testOuterSchemaNegativeOneRejectsBatchBeforeControllerSideEffects() async throws {
        try await assertInvalidOuterBatchSchemaRejected(
            schemaVersion: -1,
            peerDeviceID: "outer-schema-negative-one",
            batchIDSuffix: 211
        )
    }

    func testAnchoredLocalBatchIsDurablyQueuedWithoutCompatiblePeer() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        let batch = try makeAnchoredInsertBatchForTest()

        try await controller.acceptLocalBatch(batch)

        XCTAssertEqual(controller.unsentBatchQueueSnapshot().pendingBatches, [batch])
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 1)
        XCTAssertTrue(transport.sentBatchEnvelopes.isEmpty)
        XCTAssertNil(controller.lastSyncAt)
    }

    func testDirectlyEncodedInboundAnchoredBatchRejectsBeforeCallbacksAndAck() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(transport: transport)
        let batch = try makeAnchoredInsertBatchForTest()
        var durableCaptureCount = 0
        var receiveCount = 0
        controller.onDurablyCaptureIncomingBatch = { _ in
            durableCaptureCount += 1
            return true
        }
        controller.onBatchReceived = { _ in receiveCount += 1; return .acknowledgementPermitted }

        let data = try MultipeerSyncMessageCoding.encode(
            kind: .batchSync,
            payload: SyncBatchEnvelopeCodec.encode(batch: batch)
        )
        let dummySession = MCSession(peer: MCPeerID(displayName: "local|local-device"))
        controller.session(dummySession, didReceive: data, fromPeer: Self.remotePeerID)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(durableCaptureCount, 0)
        XCTAssertEqual(receiveCount, 0)
        XCTAssertTrue(transport.sentBatchAcknowledgements.isEmpty)
        XCTAssertEqual(controller.pendingSyncStatus.unsentBatches, 0)
        XCTAssertNil(controller.lastSyncAt)
    }

    func testLocalConvergenceReplacementRefreshesAggregateStatusImmediately() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        let container = try makeContainer()
        let viewModel = NotesViewModel(
            context: container.mainContext,
            syncController: controller,
            pendingIncomingBatchQueueFileURL: temporaryQueueFileURL(),
            pendingLocalConvergenceBatchQueueFileURL: temporaryQueueFileURL(),
            resumesPendingConvergenceOnInit: false
        )

        try await viewModel.replaceLocalConvergenceBatches([makeBatch(idSuffix: 205)])

        XCTAssertEqual(controller.pendingSyncStatus.localConvergenceObligations, 1)
        XCTAssertEqual(controller.pendingSyncStatus.totalOutboundItems, 1)

        try await viewModel.replaceLocalConvergenceBatches([])

        XCTAssertEqual(controller.pendingSyncStatus.localConvergenceObligations, 0)
        XCTAssertEqual(controller.pendingSyncStatus.totalOutboundItems, 0)
    }

    func testMYR226IOSDispatchWithholdsCoupledOrdinaryWorkWithoutCapability() async throws {
        let fixture = try makeMYR226DispatchFixture()
        let transport = FakeMyRAMSyncTransport(connectedPeers: [Self.remotePeerID])
        let controller = try makeController(unsentBatchQueueFileURL: temporaryQueueFileURL(), transport: transport)
        let owner = fixture.owner
        configureMYR226Dispatch(controller, fixture: fixture)
        let original = fixture.note.content
        let committed = try await owner.captureAndCommitTransfer(noteID: fixture.note.id, expectedBody: original,
            request: .pinSelection(range: NSRange(location: 0, length: 5), expectedText: "same "),
            operationIDReserver: fixture.reserver)
        XCTAssertTrue(committed)
        await controller.refreshPendingSyncStatus()
        XCTAssertEqual(controller.pendingSyncStatus.totalOutboundItems, 1)
        controller.recordBootstrapCapabilityForTesting(nil, forPeerDeviceID: "remote-device")
        let pin = try XCTUnwrap(fixture.note.pinnedThoughts.first)
        let other = Note(title: "Other", content: "other")
        controller.recordLocalChange(entityType: .item, entityID: fixture.note.id.uuidString,
            payload: try MyRAMSyncPayloadCoding.encode(MyRAMNoteSyncPayload(note: fixture.note)), updatedAt: .now)
        controller.recordLocalChange(entityType: .marker, entityID: pin.id.uuidString,
            payload: try MyRAMSyncPayloadCoding.encode(MyRAMPinnedThoughtSyncPayload(thought: pin)), updatedAt: .now)
        controller.recordLocalChange(entityType: .item, entityID: other.id.uuidString,
            payload: try MyRAMSyncPayloadCoding.encode(MyRAMNoteSyncPayload(note: other)), updatedAt: .now)
        await waitUntil { controller.pendingSyncStatus.legacyChanges == 4 }
        XCTAssertEqual(controller.pendingSyncStatus.legacyChanges, 4)
        await controller.flushOrdinaryLegacyForTesting()
        XCTAssertFalse(transport.sentLegacyEnvelopes.isEmpty)
        XCTAssertEqual(Set(transport.sentLegacyEnvelopes.flatMap(\.changes).map(\.entityID)), [other.id.uuidString])
        let blocked = makeBodyInsertBatch(idSuffix: 226501, noteID: fixture.note.id, base: fixture.note.content, inserted: "later")
        let unrelated = makeBodyInsertBatch(idSuffix: 226502, noteID: other.id, base: other.content, inserted: "later")
        try await controller.acceptLocalBatch(blocked)
        try await controller.acceptLocalBatch(unrelated)
        XCTAssertEqual(transport.sentBatchEnvelopes.map(\.batch), [unrelated])
        XCTAssertEqual(Set(controller.unsentBatchQueueSnapshot().pendingBatches.map(\.id)), [blocked.id, unrelated.id])
        XCTAssertTrue(transport.sentPinnedTextTransfers.isEmpty)
        XCTAssertEqual(try owner.pendingCount(), 1)
        XCTAssertEqual(fixture.note.content, "same 🌱")
    }

    func testMYR226IOSLegacyPredecessorDispatchUsesExactFrozenPinAndDoesNotStarve() async throws {
        let fixture = try makeMYR226DispatchFixture()
        XCTAssertTrue(try fixture.owner.mutate(noteID: fixture.note.id, .add("legacy predecessor")))
        let predecessor = try XCTUnwrap(fixture.owner.prepareDispatch(noteID: fixture.note.id).first)
        XCTAssertEqual(try fixture.owner.acknowledge([predecessor.id]), 1)
        let pin = try XCTUnwrap(fixture.note.pinnedThoughts.first)
        let expectedBody = fixture.note.content
        let committed = try await fixture.owner.captureAndCommitTransfer(noteID: fixture.note.id,
            expectedBody: expectedBody, request: .unpin(.init(pin)), operationIDReserver: fixture.reserver)
        XCTAssertTrue(committed)
        let transfer = try XCTUnwrap(fixture.owner.prepareTransferDelivery(noteID: fixture.note.id))
        let projection = try MyRAMSyncPayloadCoding.decodePinnedThought(from: predecessor.payload)
        let blocked = try (0..<100).map { index in
            let id = UUID()
            let payload = MyRAMPinnedThoughtSyncPayload(id: id, noteID: fixture.note.id, text: "unrepresented \(index)",
                order: index, isCollapsed: false, createdAt: projection.createdAt, modifiedAt: projection.modifiedAt,
                isDeleted: false, baseText: nil, formatting: nil)
            return try MyRAMLegacySyncPayloadBuilder.change(entityType: .marker, entityID: id, operation: .upsert,
                payload: MyRAMSyncPayloadCoding.encode(payload), updatedAt: payload.modifiedAt, originDeviceID: predecessor.originDeviceID)
        }
        let other = Note(title: "Independent", content: "unrelated")
        let independent = try MyRAMLegacySyncPayloadBuilder.change(entityType: .item, entityID: other.id, operation: .upsert,
            payload: MyRAMSyncPayloadCoding.encode(MyRAMNoteSyncPayload(note: other)), updatedAt: other.modifiedAt,
            originDeviceID: predecessor.originDeviceID)
        let queueURL = temporaryQueueFileURL()
        let changes = blocked + [predecessor, independent]
        XCTAssertTrue(FileBackedSyncQueuePersistence(fileURL: queueURL)
            .saveSnapshot(.init(pendingChanges: changes)).didPersist)
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(pendingChangesFileURL: queueURL, transport: transport)
        configureMYR226Dispatch(controller, fixture: fixture)
        let peerID = UUID().uuidString
        let peer = MCPeerID(displayName: "Remote|\(peerID)")
        await connectMYR226DispatchPeer(controller, transport: transport, peer: peer, deviceID: peerID)
        await controller.flushOrdinaryLegacyForTesting()
        XCTAssertEqual(Set(transport.sentLegacyEnvelopes.flatMap(\.changes).map(\.id)), [predecessor.id, independent.id])
        XCTAssertTrue(transport.sentPinnedTextTransfers.allSatisfy { $0 == transfer })
        let retained = await controller.legacyQueueSnapshot()
        XCTAssertEqual(retained.pendingChanges, changes)
        XCTAssertEqual(try fixture.owner.pendingCount(), 1)
        transport.connectedPeers = []
        controller.handlePeerDisconnectForTesting(peerDeviceID: peerID)
    }

    func testMYR226IOSProtectedBootstrapRetiresOnlyExactCoveredLegacyHistory() async throws {
        let fixture = try makeMYR226DispatchFixture()
        let owner = fixture.owner
        XCTAssertTrue(try owner.mutate(noteID: fixture.note.id, .add("legacy predecessor")))
        let predecessor = try XCTUnwrap(owner.prepareDispatch(noteID: fixture.note.id).first)
        XCTAssertEqual(try owner.acknowledge([predecessor.id]), 1)
        let priorNote = try MyRAMLegacySyncPayloadBuilder.change(entityType: .item, entityID: fixture.note.id, operation: .upsert,
            payload: MyRAMSyncPayloadCoding.encode(MyRAMNoteSyncPayload(note: fixture.note)), updatedAt: fixture.note.modifiedAt,
            originDeviceID: predecessor.originDeviceID)
        let pin = try XCTUnwrap(fixture.note.pinnedThoughts.first)
        let committed = try await owner.captureAndCommitTransfer(noteID: fixture.note.id, expectedBody: fixture.note.content,
            request: .unpin(.init(pin)), operationIDReserver: fixture.reserver)
        XCTAssertTrue(committed)
        let unrelated = Note(title: "Independent", content: "retained")
        let other = try MyRAMLegacySyncPayloadBuilder.change(entityType: .item, entityID: unrelated.id, operation: .upsert,
            payload: MyRAMSyncPayloadCoding.encode(MyRAMNoteSyncPayload(note: unrelated)), updatedAt: unrelated.modifiedAt,
            originDeviceID: predecessor.originDeviceID)
        let queueURL = temporaryQueueFileURL()
        let persistence = FileBackedSyncQueuePersistence(fileURL: queueURL)
        XCTAssertTrue(persistence.saveSnapshot(.init(pendingChanges: [priorNote, predecessor, other])).didPersist)
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(pendingChangesFileURL: queueURL, transport: transport)
        configureMYR226Dispatch(controller, fixture: fixture)
        let peerID = UUID().uuidString
        let peer = MCPeerID(displayName: "Remote|\(peerID)")
        await connectMYR226DispatchPeer(controller, transport: transport, peer: peer, deviceID: peerID)
        let snapshot = try XCTUnwrap(transport.sentProtectedSnapshots.last)
        XCTAssertEqual(snapshot.pendingTransferBaselineNoteIDs, [fixture.note.id])
        let coverage: Set<UUID> = [fixture.note.id]
        let malformed = SyncPeerBootstrapAcknowledgement(snapshotID: snapshot.id, coveredBatchIDs: [], coveredNoteIDs: coverage,
            coveredFormattingNoteIDs: [], coveredLegacyNoteIDs: coverage)
        await controller.handleBootstrapAcknowledgementForTesting(malformed, from: peer, protectedWire: true)
        XCTAssertEqual(persistence.loadSnapshotResult().snapshot.pendingChanges, [priorNote, predecessor, other])
        let partial = SyncPeerBootstrapAcknowledgement(snapshotID: snapshot.id, coveredBatchIDs: [], coveredNoteIDs: coverage,
            coveredFormattingNoteIDs: coverage)
        await controller.handleBootstrapAcknowledgementForTesting(partial, from: peer, protectedWire: true)
        // Sequence coverage alone does not prove the peer holds the same pins:
        // without its exact committed projection no marker history is retired.
        XCTAssertEqual(persistence.loadSnapshotResult().snapshot.pendingChanges, [priorNote, predecessor, other])
        let complete = SyncPeerBootstrapAcknowledgement(snapshotID: snapshot.id, coveredBatchIDs: [], coveredNoteIDs: coverage,
            coveredFormattingNoteIDs: coverage, coveredLegacyNoteIDs: coverage)
        await controller.handleBootstrapAcknowledgementForTesting(complete, from: peer, protectedWire: true)
        XCTAssertEqual(persistence.loadSnapshotResult().snapshot.pendingChanges, [other])
        XCTAssertEqual(try owner.pendingCount(), 1)
        XCTAssertTrue(transport.sentLegacyEnvelopes.flatMap(\.changes).contains(other))
        transport.connectedPeers = []
        controller.handlePeerDisconnectForTesting(peerDeviceID: peerID)
    }

    func testMYR226IOSWholeAckRetiresExactPredecessorAndFencesUnprovenMarker() async throws {
        let fixture = try makeMYR226DispatchFixture()
        let owner = fixture.owner
        XCTAssertTrue(try owner.mutate(noteID: fixture.note.id, .add("legacy predecessor")))
        let predecessor = try XCTUnwrap(owner.prepareDispatch(noteID: fixture.note.id).first)
        XCTAssertEqual(try owner.acknowledge([predecessor.id]), 1)
        let pin = try XCTUnwrap(fixture.note.pinnedThoughts.first)
        let committed = try await owner.captureAndCommitTransfer(noteID: fixture.note.id, expectedBody: fixture.note.content,
            request: .unpin(.init(pin)), operationIDReserver: fixture.reserver)
        XCTAssertTrue(committed)
        let removed = try MyRAMSyncPayloadCoding.decodePinnedThought(from: predecessor.payload)
        let id = UUID()
        let unknownPayload = MyRAMPinnedThoughtSyncPayload(id: id, noteID: fixture.note.id, text: "unproven", order: 0,
            isCollapsed: false, createdAt: removed.createdAt, modifiedAt: removed.modifiedAt, isDeleted: false, baseText: nil, formatting: nil)
        let unknown = try MyRAMLegacySyncPayloadBuilder.change(entityType: .marker, entityID: id, operation: .upsert,
            payload: MyRAMSyncPayloadCoding.encode(unknownPayload), updatedAt: unknownPayload.modifiedAt, originDeviceID: predecessor.originDeviceID)
        let independent = Note(title: "Independent", content: "retained")
        let other = try MyRAMLegacySyncPayloadBuilder.change(entityType: .item, entityID: independent.id, operation: .upsert,
            payload: MyRAMSyncPayloadCoding.encode(MyRAMNoteSyncPayload(note: independent)), updatedAt: independent.modifiedAt,
            originDeviceID: predecessor.originDeviceID)
        let queueURL = temporaryQueueFileURL()
        let persistence = FileBackedSyncQueuePersistence(fileURL: queueURL)
        XCTAssertTrue(persistence.saveSnapshot(.init(pendingChanges: [predecessor, unknown, other])).didPersist)
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(pendingChangesFileURL: queueURL, transport: transport)
        configureMYR226Dispatch(controller, fixture: fixture)
        let peerID = UUID().uuidString
        let peer = MCPeerID(displayName: "Remote|\(peerID)")
        await connectMYR226DispatchPeer(controller, transport: transport, peer: peer, deviceID: peerID)
        let delivery = try XCTUnwrap(transport.sentPinnedTextTransfers.first)
        // Lost bootstrap ACK: the authenticated whole group proves only the
        // exact predecessor of its own marker, not arbitrary absent pins.
        await controller.receivePinnedTextTransferAcknowledgementForTesting(.init(delivery: delivery), from: peer)
        XCTAssertEqual(try owner.pendingCount(), 0)
        XCTAssertEqual(persistence.loadSnapshotResult().snapshot.pendingChanges, [unknown, other])
        let current = try XCTUnwrap(transport.sentProtectedSnapshots.last)
        XCTAssertEqual(current.pendingTransferBaselineNoteIDs, [])
        let coverage: Set<UUID> = [fixture.note.id]
        await controller.handleBootstrapAcknowledgementForTesting(.init(snapshotID: current.id, coveredBatchIDs: [],
            coveredNoteIDs: coverage, coveredFormattingNoteIDs: coverage, coveredLegacyNoteIDs: coverage), from: peer, protectedWire: true)
        await controller.flushOrdinaryLegacyForTesting()
        XCTAssertFalse(transport.sentLegacyEnvelopes.flatMap(\.changes).contains(unknown))
        XCTAssertTrue(transport.sentLegacyEnvelopes.flatMap(\.changes).contains(other))
        XCTAssertEqual(persistence.loadSnapshotResult().snapshot.pendingChanges, [unknown, other])
        transport.connectedPeers = []
        controller.handlePeerDisconnectForTesting(peerDeviceID: peerID)
    }

    func testMYR226IOSDispatchRefreshesBootstrapWhenFirstTransferIsCommitted() async throws {
        let fixture = try makeMYR226DispatchFixture()
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        configureMYR226Dispatch(controller, fixture: fixture)
        let peerID = UUID().uuidString
        let peer = MCPeerID(displayName: "Remote|\(peerID)")
        await connectMYR226DispatchPeer(controller, transport: transport, peer: peer, deviceID: peerID)
        let before = try XCTUnwrap(transport.sentProtectedSnapshots.last)
        XCTAssertTrue(before.protectedNoteIDs.isEmpty)
        XCTAssertTrue(transport.sentPinnedTextTransfers.isEmpty)
        let original = fixture.note.content
        let committed = try await fixture.owner.captureAndCommitTransfer(noteID: fixture.note.id, expectedBody: original,
            request: .pinSelection(range: NSRange(location: 5, length: 5), expectedText: "same "),
            operationIDReserver: fixture.reserver)
        XCTAssertTrue(committed)
        await controller.flushPinnedTextTransfersForTesting()
        let after = try XCTUnwrap(transport.sentProtectedSnapshots.last)
        XCTAssertNotEqual(after.id, before.id)
        XCTAssertEqual(after.pendingTransferBaselineNoteIDs, [fixture.note.id])
        let baseline = try XCTUnwrap(after.notes.first { $0.id == fixture.note.id })
        XCTAssertEqual(baseline.body, original)
        XCTAssertEqual(baseline.pinnedText?.count, 0)
        let delivery = try XCTUnwrap(transport.sentPinnedTextTransfers.last)
        XCTAssertEqual(delivery, try fixture.owner.prepareTransferDelivery(noteID: fixture.note.id))
        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty)
        XCTAssertTrue(transport.sentBatchEnvelopes.isEmpty)
        XCTAssertEqual(try fixture.owner.pendingCount(), 1)
        transport.connectedPeers = []
        controller.handlePeerDisconnectForTesting(peerDeviceID: peerID)
    }

    func testMYR226IOSDispatchRetriesExactGroupAndAcceptsOnlyCurrentPeerWholeAck() async throws {
        let fixture = try makeMYR226DispatchFixture()
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        configureMYR226Dispatch(controller, fixture: fixture)
        let committed = try await fixture.owner.captureAndCommitTransfer(noteID: fixture.note.id, expectedBody: fixture.note.content,
            request: .pinSelection(range: NSRange(location: 0, length: 5), expectedText: "same "),
            operationIDReserver: fixture.reserver)
        XCTAssertTrue(committed)
        let peerID = UUID().uuidString
        let peer = MCPeerID(displayName: "Remote|\(peerID)")
        // The explicit current-session announcement authorizes dispatch.
        await connectMYR226DispatchPeer(controller, transport: transport, peer: peer, deviceID: peerID)
        let first = try XCTUnwrap(transport.sentPinnedTextTransfers.first)
        XCTAssertEqual(try fixture.owner.prepareTransferDelivery(noteID: fixture.note.id), first)
        let ack = SyncConvergencePinnedTextTransferAcknowledgement(delivery: first)
        let wrongPeer = MCPeerID(displayName: "Other|\(UUID().uuidString)")
        await controller.receivePinnedTextTransferAcknowledgementForTesting(ack, from: wrongPeer)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ack)) as? [String: Any])
        json["identityDigest"] = String(repeating: "0", count: 64)
        let mismatched = try JSONDecoder().decode(SyncConvergencePinnedTextTransferAcknowledgement.self,
            from: JSONSerialization.data(withJSONObject: json))
        await controller.receivePinnedTextTransferAcknowledgementForTesting(mismatched, from: peer)
        await controller.handleBatchAcknowledgementForTesting(.init(batchID: first.bodyBatchID), from: peer)
        XCTAssertEqual(try fixture.owner.pendingCount(), 1)
        transport.connectedPeers = []
        controller.handlePeerDisconnectForTesting(peerDeviceID: peerID)
        let countBeforeRestart = transport.sentPinnedTextTransfers.count
        let context = ModelContext(fixture.container)
        context.autosaveEnabled = false
        let restarted = MacLegacyOutboundOwner(context: context, conflictStore: fixture.conflicts,
            deviceID: controller.currentDeviceID)
        controller.pinnedTextOutboundOwner = restarted
        controller.buildProtectedBootstrapSnapshot = { try restarted.buildProtectedBootstrapSnapshot() }
        transport.connectedPeers = [peer]
        // No current-session capability or outstanding reservation exists yet.
        await controller.receivePinnedTextTransferAcknowledgementForTesting(ack, from: peer)
        await controller.flushPinnedTextTransfersForTesting()
        XCTAssertEqual(transport.sentPinnedTextTransfers.count, countBeforeRestart)
        XCTAssertEqual(try restarted.pendingCount(), 1)
        await connectMYR226DispatchPeer(controller, transport: transport, peer: peer, deviceID: peerID)
        XCTAssertGreaterThan(transport.sentPinnedTextTransfers.count, countBeforeRestart)
        XCTAssertTrue(transport.sentPinnedTextTransfers.allSatisfy { $0 == first })
        await controller.receivePinnedTextTransferAcknowledgementForTesting(ack, from: peer)
        XCTAssertEqual(try restarted.pendingCount(), 0)
        XCTAssertEqual(controller.pendingSyncStatus.totalOutboundItems, 0)
        XCTAssertEqual(try restarted.protectedTransferNoteIDs(), [fixture.note.id])
        XCTAssertEqual(transport.sentProtectedSnapshots.last?.pendingTransferBaselineNoteIDs, [])
        XCTAssertTrue(transport.sentLegacyEnvelopes.isEmpty)
        XCTAssertTrue(transport.sentBatchEnvelopes.isEmpty)
        transport.connectedPeers = []
        controller.handlePeerDisconnectForTesting(peerDeviceID: peerID)
    }

    private struct MYR226DispatchFixture {
        let container: ModelContainer
        let note: Note
        let owner: MacLegacyOutboundOwner
        let conflicts: SyncConflictStore
        let reserver: MYR226IOSDispatchReserver
    }

    private func makeMYR226DispatchFixture() throws -> MYR226DispatchFixture {
        let container = try makeContainer()
        let context = container.mainContext
        context.autosaveEnabled = false
        let note = Note(title: "Atomic transfer", content: "same same 🌱")
        let prepared = try NoteSequenceStateBootstrapPersistence.prepareInitialState(noteID: note.id, body: note.content)
        try NoteSequenceStateFullBodyIntegration.insertNewNote(note, preparedState: prepared, in: context)
        try context.save()
        let conflicts = SyncConflictStore(fileURL: temporaryQueueFileURL())
        let owner = MacLegacyOutboundOwner(context: context, conflictStore: conflicts,
            deviceID: MyRAMDeviceIdentity.currentDeviceID())
        return .init(container: container, note: note, owner: owner, conflicts: conflicts,
                     reserver: MYR226IOSDispatchReserver())
    }

    private func configureMYR226Dispatch(_ controller: MyRAMSyncController, fixture: MYR226DispatchFixture) {
        controller.pinnedTextOutboundOwner = fixture.owner
        controller.pinnedTextOutboundReady = { true }
        controller.onPinnedTextTransferReceived = { _, _ in nil }
        controller.buildProtectedBootstrapSnapshot = { try fixture.owner.buildProtectedBootstrapSnapshot() }
        controller.buildBootstrapSnapshot = { try SyncPeerBootstrapSnapshotPersistence.build(from: fixture.container.mainContext) }
        controller.applyBootstrapSnapshot = { _ in
            XCTFail("Unexpected inbound bootstrap in outbound-only test")
            return .init(coveredBatchIDs: [], insertedNoteIDs: [], presentationRefreshRequired: false)
        }
        controller.setBootstrapRetryDelayNanosecondsForTesting([60_000_000_000])
    }

    private func connectMYR226DispatchPeer(_ controller: MyRAMSyncController, transport: FakeMyRAMSyncTransport,
                                          peer: MCPeerID, deviceID: String) async {
        transport.connectedPeers = [peer]
        controller.recordPinnedTextTransferPeerDiscoveryForTesting(deviceID: deviceID)
        await controller.handleBootstrapCapabilityAnnouncementForTesting(from: peer,
            announcement: .init(pinnedTextTransferSchemaVersion: SyncPinnedTextTransferTransportCapability.schemaVersion), currentSession: true)
    }

    // A relaunched Mac keeps its archived MCPeerID, and the browser can report the
    // previous process's cached discovery record for it. Only the current session's
    // announcement may name the connected Mac's Verification candidate.
    func testVerificationPairIgnoresDiscoveryAndUsesCurrentSessionAnnouncement() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(
            configurationBundle: try makeVerificationCandidateBundle(candidate: "local-candidate"),
            transport: transport
        )
        let deviceID = UUID()
        let mac = MCPeerID(displayName: "Mac|\(deviceID.uuidString)")
        let browser = MCNearbyServiceBrowser(peer: MCPeerID(displayName: "iPhone|local"), serviceType: "myr227-test")
        var staleDiscovery = SyncBatchPeerCapabilityCodec.productionDiscoveryInfo(for: .macResponder)
        staleDiscovery["candidate-sha"] = "previous-process-candidate"
        controller.browser(browser, foundPeer: mac, withDiscoveryInfo: staleDiscovery)
        await waitUntil { controller.availablePeers.contains { $0.peerID == mac } }
        transport.connectedPeers = [mac]
        XCTAssertNil(controller.connectedVerificationPair)

        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(verificationCandidate: "live-candidate"), currentSession: true)
        XCTAssertEqual(controller.connectedVerificationPair,
                       "local-candidate|live-candidate|\(deviceID.uuidString)")

        // Later discovery callbacks for the same peer cannot replace the session's value.
        controller.browser(browser, foundPeer: mac, withDiscoveryInfo: staleDiscovery)
        controller.browser(browser, lostPeer: mac)
        await waitUntil { controller.availablePeers.isEmpty }
        XCTAssertEqual(controller.connectedVerificationPair,
                       "local-candidate|live-candidate|\(deviceID.uuidString)")
    }

    func testVerificationPairBelongsOnlyToTheSessionThatAnnouncedIt() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(
            configurationBundle: try makeVerificationCandidateBundle(candidate: "local-candidate"),
            transport: transport
        )
        let deviceID = UUID()
        let mac = MCPeerID(displayName: "Mac|\(deviceID.uuidString)")
        transport.connectedPeers = [mac]
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(verificationCandidate: "first-process"), currentSession: true)
        XCTAssertEqual(controller.connectedVerificationPair,
                       "local-candidate|first-process|\(deviceID.uuidString)")

        // The Mac process exits; the same persistent peer reconnects as a new process.
        transport.connectedPeers = []
        controller.handlePeerDisconnectForTesting(peerDeviceID: deviceID.uuidString)
        XCTAssertNil(controller.connectedVerificationPair)
        transport.connectedPeers = [mac]
        XCTAssertNil(controller.connectedVerificationPair)

        // Neither an announcement from a retired session nor one without a candidate binds it.
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(verificationCandidate: "first-process"), currentSession: false)
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(), currentSession: true)
        XCTAssertNil(controller.connectedVerificationPair)

        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(verificationCandidate: "second-process"), currentSession: true)
        XCTAssertEqual(controller.connectedVerificationPair,
                       "local-candidate|second-process|\(deviceID.uuidString)")

        // A peer that is no longer connected never names the pair.
        transport.connectedPeers = []
        XCTAssertNil(controller.connectedVerificationPair)
    }

    func testVerificationPairRequiresExactlyOneConnectedPeer() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(
            configurationBundle: try makeVerificationCandidateBundle(candidate: "local-candidate"),
            transport: transport
        )
        let deviceID = UUID()
        let mac = MCPeerID(displayName: "Mac|\(deviceID.uuidString)")
        let other = MCPeerID(displayName: "iPad|\(UUID().uuidString)")
        transport.connectedPeers = [mac, other]
        controller.recordPeerConnectionStateForTesting(.connected, for: mac)
        controller.recordPeerConnectionStateForTesting(.connected, for: other)
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(verificationCandidate: "live-candidate"),
            receivedOn: controller.peerConnectionForTesting(mac))
        // A second connected peer, announced or not, ends exclusive verification.
        XCTAssertNil(controller.connectedVerificationPair)
        transport.connectedPeers = [mac]
        controller.recordPeerConnectionStateForTesting(.notConnected, for: other)
        XCTAssertEqual(controller.connectedVerificationPair,
                       "local-candidate|live-candidate|\(deviceID.uuidString)")
    }

    // The MCSession is reused and a relaunched Mac keeps its MCPeerID, so neither
    // identifies the process. Only the connection a message arrived on does.
    func testVerificationPairAndCapabilitiesIgnoreAnnouncementFromEarlierConnectionOfSamePeer() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(
            configurationBundle: try makeVerificationCandidateBundle(candidate: "local-candidate"),
            transport: transport
        )
        let deviceID = UUID()
        let mac = MCPeerID(displayName: "Mac|\(deviceID.uuidString)")
        transport.connectedPeers = [mac]
        controller.recordPeerConnectionStateForTesting(.connected, for: mac)
        controller.recordPinnedTextTransferPeerDiscoveryForTesting(deviceID: deviceID.uuidString)
        let first = try XCTUnwrap(controller.peerConnectionForTesting(mac))
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(verificationCandidate: "first-process"), receivedOn: first)
        XCTAssertEqual(controller.connectedVerificationPair,
                       "local-candidate|first-process|\(deviceID.uuidString)")

        // The same MCPeerID reconnects as a new process. Before its own
        // announcement arrives, the earlier process's value is not current.
        controller.recordPeerConnectionStateForTesting(.notConnected, for: mac)
        controller.recordPeerConnectionStateForTesting(.connected, for: mac)
        let second = try XCTUnwrap(controller.peerConnectionForTesting(mac))
        XCTAssertNotEqual(first, second)
        XCTAssertNil(controller.connectedVerificationPair)

        // A message that arrived on the earlier connection but is processed
        // after the reconnect binds neither the candidate nor capability.
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(pinnedTextTransferSchemaVersion: SyncPinnedTextTransferTransportCapability.schemaVersion,
                                           verificationCandidate: "first-process"), receivedOn: first)
        XCTAssertNil(controller.connectedVerificationPair)
        XCTAssertFalse(controller.hasCurrentSessionPinnedTextTransferSupportForTesting(peerDeviceID: deviceID.uuidString))

        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(verificationCandidate: "second-process"), receivedOn: second)
        XCTAssertEqual(controller.connectedVerificationPair,
                       "local-candidate|second-process|\(deviceID.uuidString)")
        XCTAssertTrue(controller.hasCurrentSessionPinnedTextTransferSupportForTesting(peerDeviceID: deviceID.uuidString))
    }

    func testProductionControllerNeverRecordsAnnouncedVerificationCandidate() async throws {
        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(transport: transport)
        let mac = MCPeerID(displayName: "Mac|\(UUID().uuidString)")
        transport.connectedPeers = [mac]
        await controller.handleBootstrapCapabilityAnnouncementForTesting(
            from: mac, announcement: .init(verificationCandidate: "candidate"), currentSession: true)
        XCTAssertNil(controller.connectedVerificationPair)
    }

    private func makeVerificationCandidateBundle(candidate: String) throws -> Bundle {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundlePath = directory.appendingPathComponent("Verification.bundle")
        try FileManager.default.createDirectory(at: bundlePath, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.northsignalstudio.myram.myr227.test.verification",
            "NSBonjourServices": ["_myr227-test._tcp"],
            MyRAMSyncRuntimeConfiguration.candidateKey: candidate
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundlePath.appendingPathComponent("Info.plist"))
        return try XCTUnwrap(Bundle(path: bundlePath.path))
    }

    // MARK: - Helpers

    private static let remotePeerID = MCPeerID(displayName: "Remote|remote-device")

    private func makeController(
        unsentBatchQueueFileURL: URL? = nil,
        pendingChangesFileURL: URL? = nil,
        configurationBundle: Bundle = .main,
        transport: FakeMyRAMSyncTransport
    ) throws -> MyRAMSyncController {
        let controller = MyRAMSyncController(
            unsentBatchQueueFileURL: unsentBatchQueueFileURL,
            pendingChangesFileURL: pendingChangesFileURL ?? temporaryQueueFileURL(),
            startsNetworking: false,
            configurationBundle: configurationBundle,
            transport: transport
        )
        try PinnedTextOutboundOwnerTestHost.attach(to: controller, retainedBy: self)
        return controller
    }

    private func assertInvalidOuterBatchSchemaRejected(
        schemaVersion: Int,
        peerDeviceID: String,
        batchIDSuffix: Int
    ) async throws {
        let trustedPeersKey = "myram.sync.trustedPeers"
        let defaults = UserDefaults.standard
        let previousTrustedPeersValue = defaults.object(forKey: trustedPeersKey)
        let trustedPeersBefore = try propertyListData(
            forKey: trustedPeersKey,
            in: defaults
        )
        defer {
            if let previousTrustedPeersValue {
                defaults.set(previousTrustedPeersValue, forKey: trustedPeersKey)
            } else {
                defaults.removeObject(forKey: trustedPeersKey)
            }
        }

        let transport = FakeMyRAMSyncTransport(connectedPeers: [])
        let controller = try makeController(
            unsentBatchQueueFileURL: temporaryQueueFileURL(),
            transport: transport
        )
        var durableCaptureCount = 0
        var receiveCount = 0
        controller.onDurablyCaptureIncomingBatch = { _ in
            durableCaptureCount += 1
            return true
        }
        controller.onBatchReceived = { _ in
            receiveCount += 1
            return .acknowledgementPermitted
        }

        let beforeQueue = controller.unsentBatchQueueSnapshot()
        let beforePendingStatus = controller.pendingSyncStatus
        let beforePendingChangeCount = controller.pendingChangeCount
        let beforeLastSyncAt = controller.lastSyncAt
        let beforeLastErrorMessage = controller.lastErrorMessage
        let beforeLastConnectionEvent = controller.lastConnectionEvent
        let beforeConnectedPeers = controller.connectedPeers
        let beforeAvailablePeerIDs = controller.availablePeers.map(\.deviceID)
        let beforeAvailablePeerTrust = controller.availablePeers.map(\.isTrusted)
        let batch = makeBatch(idSuffix: batchIDSuffix)
        let innerPayload = try SyncBatchEnvelopeCodec.encode(batch: batch)
        let outerEnvelope = MultipeerSyncMessageEnvelope(
            kind: .batchSync,
            schemaVersion: schemaVersion,
            payload: innerPayload
        )
        let data = try JSONEncoder().encode(outerEnvelope)
        let remotePeerID = MCPeerID(
            displayName: "Remote|\(peerDeviceID)"
        )
        let dummySession = MCSession(
            peer: MCPeerID(displayName: "local|outer-schema"),
            securityIdentity: nil,
            encryptionPreference: .required
        )

        controller.session(
            dummySession,
            didReceive: data,
            fromPeer: remotePeerID
        )
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(durableCaptureCount, 0)
        XCTAssertEqual(receiveCount, 0)
        XCTAssertTrue(transport.sentBatchAcknowledgements.isEmpty)
        XCTAssertEqual(controller.unsentBatchQueueSnapshot(), beforeQueue)
        XCTAssertEqual(controller.pendingSyncStatus, beforePendingStatus)
        XCTAssertEqual(controller.pendingChangeCount, beforePendingChangeCount)
        XCTAssertEqual(controller.lastSyncAt, beforeLastSyncAt)
        XCTAssertEqual(controller.lastErrorMessage, beforeLastErrorMessage)
        XCTAssertEqual(controller.lastConnectionEvent, beforeLastConnectionEvent)
        XCTAssertEqual(controller.connectedPeers, beforeConnectedPeers)
        XCTAssertEqual(controller.availablePeers.map(\.deviceID), beforeAvailablePeerIDs)
        XCTAssertEqual(controller.availablePeers.map(\.isTrusted), beforeAvailablePeerTrust)
        XCTAssertEqual(
            try propertyListData(forKey: trustedPeersKey, in: defaults),
            trustedPeersBefore
        )
    }

    private func propertyListData(
        forKey key: String,
        in defaults: UserDefaults
    ) throws -> Data? {
        guard let value = defaults.object(forKey: key) else {
            return nil
        }
        return try PropertyListSerialization.data(
            fromPropertyList: value,
            format: .binary,
            options: 0
        )
    }

    private func deliverLegacyEnvelope(to controller: MyRAMSyncController, _ envelope: SyncEnvelope) async {
        let data = try! MultipeerSyncMessageCoding.encode(kind: .legacySyncEnvelope, payload: JSONEncoder().encode(envelope))
        let dummySession = MCSession(peer: MCPeerID(displayName: "local|local-device"))
        controller.session(dummySession, didReceive: data, fromPeer: Self.remotePeerID)
        await Task.yield()
    }

    private func deliverBatchSync(to controller: MyRAMSyncController, _ batch: SyncBatch) async {
        let data = try! MultipeerSyncMessageCoding.encodeBatch(batch)
        await deliverRawData(data, to: controller)
    }

    private func deliverBatchAcknowledgement(to controller: MyRAMSyncController, batchID: SyncBatchID) async {
        let data = try! MultipeerSyncMessageCoding.encode(
            kind: .batchAcknowledgement,
            payload: JSONEncoder().encode(SyncBatchAcknowledgement(batchID: batchID))
        )
        await deliverRawData(data, to: controller)
    }

    private func deliverRawData(_ data: Data, to controller: MyRAMSyncController) async {
        let dummySession = MCSession(peer: MCPeerID(displayName: "local|local-device"))
        controller.session(dummySession, didReceive: data, fromPeer: Self.remotePeerID)
        await Task.yield()
    }

    private func makeChange(entityID: String, originDeviceID: String) -> SyncChange {
        SyncChange(
            entityType: .item,
            entityID: entityID,
            operation: .upsert,
            payload: Data("payload".utf8),
            updatedAt: Date(timeIntervalSince1970: 1),
            originDeviceID: originDeviceID
        )
    }

    private func makeBatch(idSuffix: Int) -> SyncBatch {
        SyncBatch(
            id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", idSuffix))!,
            originDeviceID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            createdAt: Date(timeIntervalSince1970: TimeInterval(idSuffix)),
            changes: []
        )
    }

    private func makeBodyInsertBatch(
        idSuffix: Int,
        noteID: UUID,
        base: String,
        inserted: String
    ) -> SyncBatch {
        let batch = makeBatch(idSuffix: idSuffix)
        return SyncBatch(
            id: batch.id,
            originDeviceID: batch.originDeviceID,
            createdAt: batch.createdAt,
            changes: [
                .noteBodyTextInserted(.init(
                    noteID: noteID,
                    utf16Offset: base.utf16.count,
                    text: inserted,
                    modifiedAt: batch.createdAt,
                    baseContentHash: SyncBatchContentHash.sha256Hex(for: base)
                ))
            ]
        )
    }

    private func temporaryQueueFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("sync-pending-changes.json")
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema(MyRAMModelRegistry.models)
        let configuration = ModelConfiguration(
            "MyRAMSyncControllerTests-\(UUID().uuidString)",
            schema: schema,
            isStoredInMemoryOnly: true
        )
        return try ModelContainer(for: schema, configurations: configuration)
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class FakeMyRAMSyncTransport: MyRAMSyncTransporting {
    var connectedPeers: [MCPeerID]
    var suspendConnectedPeerLookups = false
    private var connectedPeerLookups: [CheckedContinuation<[MCPeerID], Never>] = []
    var suspendedConnectedPeerLookupCount: Int { connectedPeerLookups.count }

    func resumeConnectedPeerLookup(at index: Int) {
        guard connectedPeerLookups.indices.contains(index) else { return }
        connectedPeerLookups.remove(at: index).resume(returning: connectedPeers)
    }
    var suspendLegacySends = false
    private(set) var sentData: [Data] = []
    private(set) var sentLegacyEnvelopes: [SyncEnvelope] = []
    private(set) var sentBatchEnvelopes: [SyncBatchEnvelope] = []
    private(set) var sentBatchAcknowledgements: [SyncBatchAcknowledgement] = []
    private(set) var sentPinnedTextTransfers: [SyncConvergencePinnedTextTransferDelivery] = []
    private(set) var sentProtectedSnapshots: [SyncPeerBootstrapSnapshot] = []
    private(set) var invitedPeerIDs: [MCPeerID] = []
    private(set) var activeLegacySendCount = 0
    private(set) var maximumConcurrentLegacySends = 0
    private var suspendedLegacySendContinuations: [CheckedContinuation<Void, Never>] = []

    var hasSuspendedLegacySend: Bool {
        !suspendedLegacySendContinuations.isEmpty
    }

    init(connectedPeers: [MCPeerID]) {
        self.connectedPeers = connectedPeers
    }

    func invite(
        _ peerID: MCPeerID,
        context: Data,
        timeout: TimeInterval
    ) {
        invitedPeerIDs.append(peerID)
    }

    func hasConnectedPeer(_ peerID: MCPeerID) -> Bool {
        connectedPeers.contains(peerID)
    }

    var currentConnectedPeers: [MCPeerID] { connectedPeers }

    func connectedPeers() async -> [MCPeerID] {
        if suspendConnectedPeerLookups {
            return await withCheckedContinuation { connectedPeerLookups.append($0) }
        }
        return connectedPeers
    }

    func send(_ data: Data, toPeers peers: [MCPeerID], mode: MCSessionSendDataMode) async throws {
        sentData.append(data)
        let message = try MultipeerSyncMessageCoding.decodeMessage(from: data)
        switch message.kind {
        case .legacySyncEnvelope:
            activeLegacySendCount += 1
            maximumConcurrentLegacySends = max(maximumConcurrentLegacySends, activeLegacySendCount)
            sentLegacyEnvelopes.append(try JSONDecoder().decode(SyncEnvelope.self, from: message.payload))
            if suspendLegacySends {
                await withCheckedContinuation { continuation in
                    suspendedLegacySendContinuations.append(continuation)
                }
            }
            activeLegacySendCount -= 1
        case .batchSync:
            sentBatchEnvelopes.append(
                try MultipeerSyncMessageCoding.decodeBatchPayload(message.payload)
            )
        case .batchAcknowledgement:
            sentBatchAcknowledgements.append(try JSONDecoder().decode(SyncBatchAcknowledgement.self, from: message.payload))
        case .pinnedTextTransfer:
            sentPinnedTextTransfers.append(try MultipeerSyncMessageCoding.decodePinnedTextTransferPayload(message.payload))
        case .protectedBootstrapSnapshot:
            sentProtectedSnapshots.append(try MultipeerSyncMessageCoding.decodeProtectedBootstrapSnapshot(message.payload))
        case .bootstrapCapability, .bootstrapSnapshot, .bootstrapAcknowledgement, .protectedBootstrapAcknowledgement, .pinnedTextTransferAcknowledgement:
            break
        }
    }

    func resumeNextLegacySend() {
        guard !suspendedLegacySendContinuations.isEmpty else { return }
        suspendedLegacySendContinuations.removeFirst().resume()
    }

    func removeAllSentLegacyEnvelopes() {
        sentLegacyEnvelopes.removeAll()
    }
}

private actor MYR226IOSDispatchReserver: SyncOperationIDReserving {
    private let deviceID = UUID()
    private var counter: UInt64 = 0

    func reserveOperationID() async throws -> SyncOperationID {
        counter += 1
        return SyncOperationID(deviceID: deviceID, localCounter: counter)
    }
}
