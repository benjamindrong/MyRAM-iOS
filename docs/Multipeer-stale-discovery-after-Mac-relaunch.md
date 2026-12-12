# Stale Mac Verification candidate after a Mac relaunch — root cause

## Observation
MYR-226 run `20261211T213358Z-59202-b99280aa-6696ccd75f86` (candidate `6696ccd7…`) failed in
`physical-pin-iphone`: the iPhone's `connectedVerificationPair` reported
`6696ccd7…|ac432521…|09B6DC06-…`. `ac432521…` was the previous candidate, whose Mac process
(run `20261211T213149Z-58312-9c7766a9-ac43252141d9`) had exited about two minutes earlier.
The rerun on the same commit (`20261211T213543Z-60040-67726b18-6696ccd75f86`) passed.

## Facts established from code and evidence
1. The Mac reuses one MCPeerID across launches. `MyRAMSyncDeviceIdentityStore.resolvePeerID`
   unarchives the `myram.sync.mpcPeerID` archive from app defaults. Every Mac Test Host log
   in both runs shows the same local peer: `Ben's Mac mini|09B6DC06-…#748744f1…`.
2. The iPhone app is a fresh process for each XCUITest run, so its in-memory
   `discoveredMacCandidateByPeerID` starts empty. The stale value therefore came from
   discovery info that MultipeerConnectivity delivered in `foundPeer` for the new process.
   That info was the earlier process's cached Bonjour TXT record for the same persistent
   service instance (same MCPeerID).
3. MultipeerConnectivity has no callback for a changed discovery-info record when the peer
   is still considered found. In the failing run the Mac connected 5.7 s after launch. The
   test then waited about 37 s and no corrective `foundPeer` arrived. `foundPeer` overwrote
   the map on every delivery, so a later delivery would have fixed it. None came.
4. Pairing happened anyway because invitation and trust use the MCPeerID, not the TXT
   record. Only facts describing the advertiser's process were stale.

Conclusion: with a persistent MCPeerID, discovery info cannot reliably describe the live
advertiser process, and the browser API has no way to detect or refresh it. No ordering of
`foundPeer`/`lostPeer` handling or delay fixes this. Process-specific facts must come from
the connected session.

## Fix
- The Mac sends its Verification candidate in the session's
  `SyncPeerBootstrapCapabilityAnnouncement` (`verificationCandidate`, optional, omitted by
  production builds). It is removed from the discovery info.
- The iPhone stores the candidate per peer device only when the announcement arrives on the
  current session from a connected peer. Disconnect clears it
  (`handlePeerDisconnect`). `connectedVerificationPair` reads only this value, and only
  while that peer is still connected.
- `foundPeer`/`lostPeer` no longer handle the candidate, so a stale record cannot reach the
  pair.

## Production capability discovery values
On the iPhone, the Mac is always the responder: the iPhone sends the invitation, so it never
receives the Mac's invitation context. That makes discovery info its only source for:
- batch schemas (`batch-schemas`), which decide v2 envelopes and `hasExplicitCurrentSessionV2Support`;
- the bootstrap marker (`bootstrap-snapshot`), which `hasExplicitCurrentSessionBootstrapV1Support` binds to the session;
- the structural-mark marker (`structural-mark-schema`), which is combined with the bootstrap snapshot's version.

All of these can be stale in the same way after the Mac relaunches as a different build:
- Stale-negative (the Mac was upgraded): v2, structural marks, and pinned-text transfer
  (which requires current-session v2 and structural-mark support) stay off until the record
  refreshes. This degrades sync but never corrupts data.
- Stale-positive (the Mac was downgraded to an older build): the iPhone could pick
  v2/structural-mark paths the live Mac does not support. Pinned-text transfer is still
  gated by the current-session announcement, and structural marks also need the session's
  bootstrap evidence.

This needs the Mac's advertised capability values to change between two Mac builds that
keep the same MCPeerID. A plain relaunch of the same build is not affected. The fix that prevents this is the same principle: derive
capabilities from the current-session announcement and use discovery only to decide
whether to invite. That changes the capability protocol, so it is proposed as a separate
follow-up.
