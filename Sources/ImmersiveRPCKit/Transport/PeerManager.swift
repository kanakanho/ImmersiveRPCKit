//
//  PeerManager.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

@preconcurrency import MultipeerConnectivity

/// MultipeerConnectivity を使ったトランスポート（ローカルネットワーク用）
@available(visionOS 26.0, *)
@MainActor
public class PeerManager: NSObject, RPCTransport {
    private var sendExchangeDataWrapper: ExchangeDataWrapper
    private var receiveExchangeDataWrapper: ExchangeDataWrapper
    private var peerWrapper: RPCPeerWrapper
    private var sendStreamTask: Task<Void, Never>?
    private let serviceType: String
    public nonisolated let session: MCSession
    private var advertiser: MCNearbyServiceAdvertiser
    private var browser: MCNearbyServiceBrowser
    /// `RPCPeer.key`（= `MCPeerID.displayName`）から接続中の `MCPeerID` を引く
    private var mcPeers: [String: MCPeerID] = [:]
    /// 探索中か（`stop()` / `disconnect()` の後に、切断の通知で探索を再開しないため）
    private var isDiscovering = false
    /// 同じ key を名乗る別の端末による乗っ取りを防ぐ
    private var handshake = PeerHandshake<MCPeerID>()

    public init(
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        peerWrapper: RPCPeerWrapper,
        serviceType: String = "ImmersiveRPCKit"
    ) {
        self.sendExchangeDataWrapper = sendExchangeDataWrapper
        self.receiveExchangeDataWrapper = receiveExchangeDataWrapper
        self.peerWrapper = peerWrapper
        self.serviceType = serviceType

        // displayName に key を入れ、受信側で同じ RPCPeer.id を計算できるようにする
        let peerID = MCPeerID(displayName: peerWrapper.mine.key)
        session = MCSession(peer: peerID, securityIdentity: nil, encryptionPreference: .required)
        advertiser = MCNearbyServiceAdvertiser(peer: peerID, discoveryInfo: nil, serviceType: serviceType)
        browser = MCNearbyServiceBrowser(peer: peerID, serviceType: serviceType)

        super.init()

        session.delegate = self
        advertiser.delegate = self
        browser.delegate = self

        startSendStreamListener()
    }

    @available(*, deprecated, renamed: "init(sendExchangeDataWrapper:receiveExchangeDataWrapper:peerWrapper:serviceType:)")
    public convenience init(
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        mcPeerIDUUIDWrapper: RPCPeerWrapper,
        serviceType: String = "ImmersiveRPCKit"
    ) {
        self.init(
            sendExchangeDataWrapper: sendExchangeDataWrapper,
            receiveExchangeDataWrapper: receiveExchangeDataWrapper,
            peerWrapper: mcPeerIDUUIDWrapper,
            serviceType: serviceType
        )
    }

    deinit {
        sendStreamTask?.cancel()
    }

    private func startSendStreamListener() {
        sendStreamTask = Task { @MainActor [weak self] in
            guard let stream = self?.sendExchangeDataWrapper.stream else { return }
            for await value in stream {
                guard !Task.isCancelled, let self else { break }
                self.sendExchangeDataDidChange(value)
            }
        }
    }

    func sendExchangeDataDidChange(_ exchangeData: ExchangeData) {
        if exchangeData.peerId != 0 {
            guard
                let peer = peerWrapper.peer(for: exchangeData.peerId),
                let mcPeerID = mcPeers[peer.key]
            else {
                print("Error: PeerID not found")
                return
            }
            sendRPC(exchangeData.data, to: [mcPeerID], delivery: exchangeData.delivery)
        } else {
            sendRPC(exchangeData.data, to: Array(mcPeers.values), delivery: exchangeData.delivery)
        }
    }

    public func start() {
        isDiscovering = true
        advertiser.startAdvertisingPeer()
        browser.startBrowsingForPeers()
    }

    public func stop() {
        isDiscovering = false
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
    }

    public func disconnect() {
        stop()
        session.disconnect()
        for key in mcPeers.keys {
            peerWrapper.remove(key: key)
        }
        mcPeers.removeAll()
        handshake.removeAll()
    }

    private func sendRPC(_ data: Data, to peerIDs: [MCPeerID], delivery: RPCDelivery) {
        guard !peerIDs.isEmpty else { return }
        let mode: MCSessionSendDataMode = delivery == .reliable ? .reliable : .unreliable
        do {
            try session.send(data, toPeers: peerIDs, with: mode)
        } catch {
            print("Error sending message: \(error.localizedDescription)")
        }
    }
}

// MARK: - Handshake

@available(visionOS 26.0, *)
extension PeerManager {
    private func sendHello(to peerID: MCPeerID) {
        do {
            try session.send(
                PeerHandshake<MCPeerID>.hello(secret: peerWrapper.handshakeSecret), toPeers: [peerID], with: .reliable)
        } catch {
            print("Error sending hello: \(error.localizedDescription)")
        }
    }

    private func received(_ data: Data, from peerID: MCPeerID) {
        let key = peerID.displayName
        if let secret = PeerHandshake<MCPeerID>.secret(fromHello: data) {
            switch handshake.receiveHello(key: key, secret: secret, from: peerID) {
            case .accept:
                mcPeers[key] = peerID
                peerWrapper.add(RPCPeer(key: key))
                print("Peer \(key) accepted. Standby count: \(peerWrapper.standby.count)")
            case .reject:
                print("[ImmersiveRPCKit] Ignored a connection that claims the key \(key) of a connected peer")
            }
            return
        }
        // 受け入れた接続からの RPC だけを、その key の送信元として渡す
        guard handshake.isAccepted(peerID, key: key) else { return }
        receiveExchangeDataWrapper.setData(data, from: RPCPeer.stableID(for: key))
    }
}

@available(visionOS 26.0, *)
extension PeerManager: MCSessionDelegate {
    public nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        Task { @MainActor in
            print("Peer \(peerID.displayName) changed state to \(state)")
            let key = peerID.displayName
            if state == .connected {
                // 相手が hello を返してきて受け入れるまでは、standby に入れない
                sendHello(to: peerID)
            }
            if state == .notConnected {
                // 再接続で別の MCPeerID に置き換わっている場合や、受け入れていない接続なら消さない
                guard handshake.disconnected(peerID, key: key) else { return }
                mcPeers[key] = nil
                peerWrapper.remove(key: key)

                // 探索中なら、アドバタイズ・ブラウジングを再起動して再接続を待ち受ける
                guard isDiscovering else { return }
                advertiser.stopAdvertisingPeer()
                browser.stopBrowsingForPeers()

                advertiser.delegate = self
                browser.delegate = self
                advertiser.startAdvertisingPeer()
                browser.startBrowsingForPeers()
            }
        }
    }

    public nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        Task { @MainActor in
            received(data, from: peerID)
        }
    }

    // Unused delegate methods
    public nonisolated func session(
        _ session: MCSession, didReceive stream: InputStream, withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {}
    public nonisolated func session(
        _ session: MCSession, didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID, with progress: Progress
    ) {}
    public nonisolated func session(
        _ session: MCSession, didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?
    ) {}
}

@available(visionOS 26.0, *)
extension PeerManager: MCNearbyServiceAdvertiserDelegate {
    public nonisolated func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        invitationHandler(true, session)
    }

    public nonisolated func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error
    ) {
        Task { @MainActor in
            print("Failed to start advertising: \(error.localizedDescription)")
        }
    }
}

@available(visionOS 26.0, *)
extension PeerManager: MCNearbyServiceBrowserDelegate {
    public nonisolated func browser(
        _ browser: MCNearbyServiceBrowser,
        foundPeer peerID: MCPeerID,
        withDiscoveryInfo info: [String: String]?
    ) {
        Task { @MainActor in
            print("Found peer: \(peerID.displayName)")

            // すでに接続済みのピアは招待しない
            let alreadyConnected = session.connectedPeers.contains(where: {
                $0.displayName == peerID.displayName
            })
            guard !alreadyConnected else {
                print("Peer \(peerID.displayName) is already connected. Skipping invite.")
                return
            }

            // 相互招待を防ぐため、自分のUUIDが相手より辞書順で大きい場合のみ招待する
            // これにより、3台以上でもどちらか一方のみが招待を送る
            let myName = session.myPeerID.displayName
            guard myName > peerID.displayName else {
                print("Peer \(peerID.displayName) will invite us (their UUID is larger). Waiting.")
                return
            }

            browser.invitePeer(peerID, to: session, withContext: nil, timeout: 10)
        }
    }

    public nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        Task { @MainActor in
            print("Lost peer: \(peerID.displayName)")
        }
    }
}
