//
//  HybridTransport.swift
//  ImmersiveRPCKit
//

import Foundation

/// 複数のトランスポートを同時に使うトランスポート
///
/// 例えば MultipeerConnectivity と WebSocket を同時に動かし、
/// 近くの端末とは MC で、離れた端末とは中継サーバー経由で通信できます。
///
/// - 各経路で見つかった Peer は 1 つの `standby` にまとめます。同じ端末が複数の経路で見えていても 1 件です
/// - unicast は、宛先が見えている経路のうち `kinds` の前にあるものを使います
/// - broadcast は、各端末に 1 回だけ届くように経路を振り分けます
/// - 受信したデータは経路に関係なく `receiveExchangeDataWrapper` に流します
///
/// ```swift
/// let transport = HybridTransport(
///     kinds: [.multipeer(serviceType: "MyApp"), .webSocket(url: serverURL, room: "lab")],
///     sendExchangeDataWrapper: send,
///     receiveExchangeDataWrapper: receive,
///     peerWrapper: peers
/// )
/// transport.start()
/// ```
///
/// 個々の経路は `routes` から取り出して、別々に止めたり再開したりできます。
@available(visionOS 26.0, *)
@MainActor
public final class HybridTransport: RPCTransport {
    /// 1 つの経路
    public struct Route {
        public let kind: RPCTransportKind
        public let transport: any RPCTransport
        let send: ExchangeDataWrapper
        let receive: ExchangeDataWrapper
        let peers: RPCPeerWrapper
    }

    /// 経路の一覧（優先度の高い順）
    public let routes: [Route]

    private let receiveExchangeDataWrapper: ExchangeDataWrapper
    private let peerWrapper: RPCPeerWrapper
    private var tasks: [Task<Void, Never>] = []

    public convenience init(
        kinds: [RPCTransportKind],
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        peerWrapper: RPCPeerWrapper
    ) {
        self.init(
            kinds: kinds,
            sendExchangeDataWrapper: sendExchangeDataWrapper,
            receiveExchangeDataWrapper: receiveExchangeDataWrapper,
            peerWrapper: peerWrapper,
            makeTransport: { kind, send, receive, peers in
                kind.makeTransport(
                    sendExchangeDataWrapper: send,
                    receiveExchangeDataWrapper: receive,
                    peerWrapper: peers
                )
            }
        )
    }

    /// テストなどで経路ごとのトランスポートを差し替えるための初期化
    init(
        kinds: [RPCTransportKind],
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        peerWrapper: RPCPeerWrapper,
        makeTransport: (RPCTransportKind, ExchangeDataWrapper, ExchangeDataWrapper, RPCPeerWrapper) -> any RPCTransport
    ) {
        self.receiveExchangeDataWrapper = receiveExchangeDataWrapper
        self.peerWrapper = peerWrapper
        // 経路ごとに専用のラッパーを渡し、どの経路にどの Peer がいるかを区別する
        self.routes = kinds.map { kind in
            let send = ExchangeDataWrapper()
            let receive = ExchangeDataWrapper()
            let peers = RPCPeerWrapper(sharingIdentityWith: peerWrapper)
            return Route(
                kind: kind,
                transport: makeTransport(kind, send, receive, peers),
                send: send,
                receive: receive,
                peers: peers
            )
        }

        for route in routes {
            route.peers.addStandbyObserver { [weak self] in
                MainActor.assumeIsolated { self?.mergeStandby() }
            }
            let stream = route.receive.stream
            tasks.append(
                Task { [weak self] in
                    for await value in stream {
                        guard !Task.isCancelled, let self else { break }
                        self.receiveExchangeDataWrapper.send(value)
                    }
                })
        }

        let sendStream = sendExchangeDataWrapper.stream
        tasks.append(
            Task { [weak self] in
                for await value in sendStream {
                    guard !Task.isCancelled, let self else { break }
                    self.dispatch(value)
                }
            })
    }

    deinit {
        for task in tasks { task.cancel() }
    }

    // MARK: - RPCTransport

    public func start() {
        for route in routes { route.transport.start() }
    }

    public func stop() {
        for route in routes { route.transport.stop() }
    }

    public func disconnect() {
        for route in routes { route.transport.disconnect() }
    }

    /// 指定した Peer へ送るときに使う経路（どの経路でも見えていなければ `nil`）
    public func route(for peerId: Int) -> Route? {
        routes.first { $0.peers.peer(for: peerId) != nil }
    }

    // MARK: - Send

    func dispatch(_ exchangeData: ExchangeData) {
        if exchangeData.peerId != 0 {
            guard let route = route(for: exchangeData.peerId) else {
                print("Error: PeerID not found")
                return
            }
            route.send.send(exchangeData)
            return
        }

        // broadcast: 優先度の高い経路から順に、まだ届けていない Peer にだけ送る
        var covered = Set<String>()
        for route in routes {
            let peers = route.peers.standby
            let remaining = peers.filter { !covered.contains($0.key) }
            if remaining.count == peers.count {
                if !peers.isEmpty { route.send.send(exchangeData) }
            } else {
                for peer in remaining {
                    route.send.setData(exchangeData.data, to: peer.id, delivery: exchangeData.delivery)
                }
            }
            covered.formUnion(peers.map(\.key))
        }
    }

    // MARK: - Peers

    /// 各経路の `standby` を 1 つにまとめる（重複は除き、既存の並び順は保つ）
    private func mergeStandby() {
        var merged: [RPCPeer] = []
        var seen = Set<String>()
        for route in routes {
            for peer in route.peers.standby where seen.insert(peer.key).inserted {
                merged.append(peer)
            }
        }
        let kept = peerWrapper.standby.filter { seen.contains($0.key) }
        let keptKeys = Set(kept.map(\.key))
        let next = kept + merged.filter { !keptKeys.contains($0.key) }
        if next.map(\.key) != peerWrapper.standby.map(\.key) {
            peerWrapper.standby = next
        }
    }
}
