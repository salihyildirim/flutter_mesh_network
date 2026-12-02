import Foundation
import MultipeerConnectivity
import Flutter

/// MultipeerConnectivity: the iOS counterpart of Android's Wi-Fi Aware
/// (opt-in `TransportType.nearby`; links iOS devices only).
///
/// Messages are opaque strings (base64 frames) produced and checked in
/// Dart. Bonjour discovery info carries only the user id — names and
/// positions travel inside (sealable) messages, never in clear-text
/// discovery records. All state is touched on the main queue.
final class MeshConnectivityHandler: NSObject {

    private static let peerPrefix = "MSH_"
    private static let defaultServiceType = "mesh-net"

    private var peerID: MCPeerID?
    private var peerUserId = ""
    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    /// Strong for the same reason as in BlePeripheralHandler: nothing else
    /// keeps the channel alive after registration.
    private var methodChannel: FlutterMethodChannel?

    private var serviceType = defaultServiceType
    private var userId = ""

    /// MCPeerID.displayName -> user id
    private var peerUserIds: [String: String] = [:]
    /// user id -> MCPeerID
    private var connectedPeers: [String: MCPeerID] = [:]

    var logging = false

    func setMethodChannel(_ channel: FlutterMethodChannel) {
        methodChannel = channel
    }

    // MARK: - Public API

    func isAvailable() -> Bool { true }

    func startPublishing(serviceName: String, userId: String) -> Bool {
        if advertiser != nil { return true }
        self.userId = userId
        serviceType = Self.validServiceType(serviceName)
        let session = ensureSession()
        guard let peer = peerID else { return false }
        let advertiser = MCNearbyServiceAdvertiser(
            peer: peer,
            discoveryInfo: ["userId": String(userId.prefix(200))],
            serviceType: serviceType
        )
        advertiser.delegate = self
        advertiser.startAdvertisingPeer()
        self.advertiser = advertiser
        _ = session
        log("Advertising started")
        return true
    }

    func startSubscribing(serviceName: String) -> Bool {
        if browser != nil { return true }
        serviceType = Self.validServiceType(serviceName)
        _ = ensureSession()
        guard let peer = peerID else { return false }
        let browser = MCNearbyServiceBrowser(peer: peer, serviceType: serviceType)
        browser.delegate = self
        browser.startBrowsingForPeers()
        self.browser = browser
        log("Browsing started")
        return true
    }

    func sendMessage(peerId: String, data: String) -> Bool {
        guard let session = session,
              let target = connectedPeers[peerId],
              session.connectedPeers.contains(target),
              let payload = data.data(using: .utf8) else { return false }
        do {
            try session.send(payload, toPeers: [target], with: .reliable)
            return true
        } catch {
            log("Send failed: \(error.localizedDescription)")
            return false
        }
    }

    func broadcastMessage(data: String) -> Int {
        guard let session = session, !session.connectedPeers.isEmpty,
              let payload = data.data(using: .utf8) else { return 0 }
        do {
            try session.send(payload, toPeers: session.connectedPeers, with: .reliable)
            return session.connectedPeers.count
        } catch {
            log("Broadcast failed: \(error.localizedDescription)")
            return 0
        }
    }

    func getPeers() -> [[String: String]] {
        guard let session = session else { return [] }
        return session.connectedPeers.map { peer in
            ["id": peerUserIds[peer.displayName] ?? peer.displayName]
        }
    }

    func stopPublish() {
        advertiser?.stopAdvertisingPeer()
        advertiser = nil
    }

    func stopSubscribe() {
        browser?.stopBrowsingForPeers()
        browser = nil
    }

    func stop() {
        stopPublish()
        stopSubscribe()
        session?.disconnect()
        session = nil
        // peerID is kept: recreating it on every start makes peers see a new
        // device each time and triggers reconnect churn.
        connectedPeers.removeAll()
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

    /// Bonjour service types are 1–15 lowercase letters, digits or hyphens.
    private static func validServiceType(_ name: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        let ok = !name.isEmpty && name.count <= 15 &&
            name.unicodeScalars.allSatisfy { allowed.contains($0) }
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
            guard let self = self, let session = self.session,
                  peerID.displayName.hasPrefix(Self.peerPrefix) else {
                invitationHandler(false, nil)
                return
            }
            invitationHandler(true, session)
        }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.log("Advertising failed: \(error.localizedDescription)")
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
        let peerUserId = info?["userId"] ?? displayName
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let session = self.session,
                  displayName.hasPrefix(Self.peerPrefix), !peerUserId.isEmpty else { return }
            self.peerUserIds[displayName] = peerUserId
            self.connectedPeers[peerUserId] = peerID
            // Both sides browse and advertise; if both invited, sessions would
            // flap. The peer with the smaller name invites.
            if (self.peerID?.displayName ?? "") < displayName {
                browser.invitePeer(peerID, to: session, withContext: nil, timeout: 10)
            }
            self.invokeFlutter("onPeerDiscovered", arguments: ["id": peerUserId])
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        let displayName = peerID.displayName
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let uid = self.peerUserIds[displayName] {
                self.connectedPeers.removeValue(forKey: uid)
            }
            self.peerUserIds.removeValue(forKey: displayName)
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.log("Browsing failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - MCSessionDelegate

extension MeshConnectivityHandler: MCSessionDelegate {

    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        guard state == .notConnected else { return }
        let displayName = peerID.displayName
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let uid = self.peerUserIds[displayName] else { return }
            self.connectedPeers.removeValue(forKey: uid)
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
