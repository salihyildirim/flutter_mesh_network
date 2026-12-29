import Foundation
import MultipeerConnectivity
import Flutter

/// MultipeerConnectivity: the iOS counterpart of Android's Wi-Fi Aware
/// (opt-in `TransportType.nearby`; links iOS devices only). Experimental —
/// not verified on physical devices.
///
/// Messages are opaque strings (base64 frames) produced and checked in
/// Dart. Bonjour discovery info carries only the user id — names and
/// positions travel inside (sealable) messages, never in clear-text
/// discovery records. All state is touched on the main queue.
final class MeshConnectivityHandler: NSObject {

    private static let peerPrefix = "MSH_"
    private static let defaultServiceType = "mesh-net"
    private static let inviteTimeout: TimeInterval = 10
    private static let reinviteDelay: TimeInterval = 5

    private var peerID: MCPeerID?
    private var peerUserId = ""
    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    /// Strong for the same reason as in BlePeripheralHandler: nothing else
    /// keeps the channel alive after registration.
    private var methodChannel: FlutterMethodChannel?

    private var userId = ""

    /// MCPeerID.displayName -> user id, as discovery or an invitation told it.
    private var peerUserIds: [String: String] = [:]
    /// The peers the browser sees right now, by display name.
    private var foundPeers: [String: MCPeerID] = [:]

    var logging = false

    func setMethodChannel(_ channel: FlutterMethodChannel) {
        methodChannel = channel
    }

    // MARK: - Public API

    /// What Info.plist lacks for Bonjour discovery under `serviceName`, or
    /// nil. Without the declaration iOS refuses to browse and advertise, and
    /// says so only in a delegate error.
    func setupProblem(serviceName: String) -> String? {
        let type = Self.validServiceType(serviceName)
        let declared = (Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? [])
            .map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        if declared.contains("_\(type)._tcp") { return nil }
        return "Info.plist does not list _\(type)._tcp under NSBonjourServices, which the nearby "
            + "transport (MultipeerConnectivity) needs to find other devices. Add _\(type)._tcp "
            + "and _\(type)._udp there, and NSLocalNetworkUsageDescription, in "
            + "ios/Runner/Info.plist (see \"iOS setup\" in the flutter_mesh_network README)."
    }

    func startPublishing(serviceName: String, userId: String) -> Bool {
        if advertiser != nil { return true }
        self.userId = userId
        _ = ensureSession()
        guard let peer = peerID else { return false }
        let advertiser = MCNearbyServiceAdvertiser(
            peer: peer,
            discoveryInfo: ["userId": wireUserId],
            serviceType: Self.validServiceType(serviceName)
        )
        advertiser.delegate = self
        advertiser.startAdvertisingPeer()
        self.advertiser = advertiser
        log("Advertising started")
        return true
    }

    func startSubscribing(serviceName: String) -> Bool {
        if browser != nil { return true }
        _ = ensureSession()
        guard let peer = peerID else { return false }
        let browser = MCNearbyServiceBrowser(peer: peer, serviceType: Self.validServiceType(serviceName))
        browser.delegate = self
        browser.startBrowsingForPeers()
        self.browser = browser
        log("Browsing started")
        return true
    }

    func sendMessage(peerId: String, data: String) -> Bool {
        guard let session = session,
              let target = session.connectedPeers.first(where: { id(of: $0) == peerId }),
              let payload = data.data(using: .utf8) else { return false }
        do {
            try session.send(payload, toPeers: [target], with: .reliable)
            return true
        } catch {
            log("Send failed: \(error.localizedDescription)")
            return false
        }
    }

    func getPeers() -> [[String: String]] {
        guard let session = session else { return [] }
        return session.connectedPeers.map { ["id": id(of: $0)] }
    }

    /// Ends discovery and every connection. Nothing answers afterwards.
    func stop() {
        advertiser?.stopAdvertisingPeer()
        advertiser = nil
        browser?.stopBrowsingForPeers()
        browser = nil
        session?.disconnect()
        session = nil
        // peerID is kept: recreating it on every start makes peers see a new
        // device each time and triggers reconnect churn.
        foundPeers.removeAll()
        peerUserIds.removeAll()
    }

    // MARK: - Helpers

    private func ensureSession() -> MCSession {
        if let session = session { return session }
        // MCPeerID rejects display names over 63 UTF-8 bytes (it throws an
        // Objective-C exception that would crash the app): keep it short.
        let shortId = String(decoding: userId.utf8.prefix(40), as: UTF8.self)
        let peer: MCPeerID
        if let existing = peerID, peerUserId == userId {
            peer = existing
        } else {
            peer = MCPeerID(displayName: Self.peerPrefix + shortId)
            peerUserId = userId
        }
        let session = MCSession(peer: peer, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        peerID = peer
        self.session = session
        return session
    }

    /// This device's user id as discovery records and invitations carry it:
    /// at most 200 UTF-8 bytes. A Bonjour TXT entry holds 255 bytes, key
    /// included, and MultipeerConnectivity raises an exception on a longer
    /// one.
    private var wireUserId: String {
        String(decoding: userId.utf8.prefix(200), as: UTF8.self)
    }

    /// The user id behind a peer: what discovery or its invitation said, else
    /// what its display name carries (the whole id unless it was cut short).
    private func id(of peer: MCPeerID) -> String {
        peerUserIds[peer.displayName] ?? String(peer.displayName.dropFirst(Self.peerPrefix.count))
    }

    /// Both sides browse and advertise; if both invited, sessions would flap.
    /// The peer with the smaller name invites — again after a connection was
    /// lost, for as long as the browser still sees the other side.
    private func invite(_ peer: MCPeerID) {
        // The browser's own object for that peer: it is the one the browser
        // can invite.
        guard let session = session, let browser = browser, let me = peerID,
              let found = foundPeers[peer.displayName],
              !session.connectedPeers.contains(found),
              me.displayName < found.displayName else { return }
        browser.invitePeer(found, to: session, withContext: Data(wireUserId.utf8), timeout: Self.inviteTimeout)
    }

    /// Discovery could not start — typically the user refused local-network
    /// access. Nothing works then: say so instead of looking active.
    private func failed(_ what: String, _ error: Error) {
        log("\(what) failed: \(error.localizedDescription)")
        stop()
        invokeFlutter("onAvailabilityChanged", arguments: false)
    }

    /// Bonjour service types are 1–15 lowercase letters, digits or hyphens,
    /// with a letter, no hyphen at either end and no two in a row.
    /// MultipeerConnectivity raises an exception on anything else; Dart
    /// refuses such names before they get here, this is the second line.
    private static func validServiceType(_ name: String) -> String {
        let letters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz")
        let allowed = letters.union(CharacterSet(charactersIn: "0123456789-"))
        let scalars = name.unicodeScalars
        let ok = !name.isEmpty && scalars.count <= 15
            && scalars.allSatisfy { allowed.contains($0) }
            && scalars.contains(where: { letters.contains($0) })
            && !name.hasPrefix("-") && !name.hasSuffix("-") && !name.contains("--")
        return ok ? name : defaultServiceType
    }

    private func invokeFlutter(_ method: String, arguments: Any?) {
        methodChannel?.invokeMethod(method, arguments: arguments)
    }

    private func log(_ message: String) {
        if logging { NSLog("[MeshNet] MPC: %@", message) }
    }
}

// MARK: - MCNearbyServiceAdvertiserDelegate

extension MeshConnectivityHandler: MCNearbyServiceAdvertiserDelegate {

    func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let session = self.session, self.advertiser === advertiser,
                  peerID.displayName.hasPrefix(Self.peerPrefix) else {
                invitationHandler(false, nil)
                return
            }
            // The inviter names itself, so its id is known even before this
            // side's browser has found it.
            if let context = context, context.count <= 255,
               let id = String(data: context, encoding: .utf8), !id.isEmpty {
                self.peerUserIds[peerID.displayName] = id
            }
            invitationHandler(true, session)
        }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.advertiser === advertiser else { return }
            self.failed("Advertising", error)
        }
    }
}

// MARK: - MCNearbyServiceBrowserDelegate

extension MeshConnectivityHandler: MCNearbyServiceBrowserDelegate {

    func browser(
        _ browser: MCNearbyServiceBrowser,
        foundPeer peerID: MCPeerID,
        withDiscoveryInfo info: [String: String]?
    ) {
        let displayName = peerID.displayName
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.browser === browser,
                  displayName.hasPrefix(Self.peerPrefix) else { return }
            if let id = info?["userId"], !id.isEmpty {
                self.peerUserIds[displayName] = id
            }
            self.foundPeers[displayName] = peerID
            self.invite(peerID)
            self.invokeFlutter("onPeerDiscovered", arguments: ["id": self.id(of: peerID)])
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        let displayName = peerID.displayName
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.browser === browser else { return }
            self.foundPeers.removeValue(forKey: displayName)
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.browser === browser else { return }
            self.failed("Browsing", error)
        }
    }
}

// MARK: - MCSessionDelegate

extension MeshConnectivityHandler: MCSessionDelegate {

    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        guard state == .notConnected else { return }
        // The connection is gone (or an invitation was not answered) while
        // the peer may still be in range: try again, at a calm pace.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reinviteDelay) { [weak self] in
            self?.invite(peerID)
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        // Frames are base64 text; anything larger than a frame can be is junk.
        guard data.count <= 96 * 1024, let message = String(data: data, encoding: .utf8) else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.invokeFlutter("onMessageReceived", arguments: message)
        }
    }

    func session(
        _ session: MCSession,
        didReceive stream: InputStream,
        withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {}

    func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {}

    func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {}
}
