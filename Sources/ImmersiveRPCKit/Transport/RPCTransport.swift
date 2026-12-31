//
//  RPCTransport.swift
//  ImmersiveRPCKit
//

import Foundation

// MARK: - RPCTransport

/// `RPCModel` と他端末をつなぐ通信層
///
/// 実装は `sendExchangeDataWrapper` に書き込まれたデータを他端末へ送り、
/// 受け取ったデータを `receiveExchangeDataWrapper` に流し、
/// 接続中の Peer を `RPCPeerWrapper.standby` に反映します。
///
/// - `PeerManager`: MultipeerConnectivity（同じローカルネットワーク内の端末同士で直接通信）
/// - `WebSocketPeerManager`: WebSocket（中継サーバー経由でインターネット越しに通信）
/// - `HybridTransport`: 上の複数を同時に使い、Peer ごとに経路を選ぶ
@available(visionOS 26.0, *)
@MainActor
public protocol RPCTransport: AnyObject {
    /// 接続を開始する
    func start()
    /// 新しい接続の受け付けを止める
    ///
    /// MultipeerConnectivity では探索だけを止め、確立済みの接続は維持します。
    /// WebSocket ではサーバーとの接続を閉じます。
    func stop()
    /// すべての接続を切断し、`standby` を空にする
    ///
    /// トランスポートを切り替える前に呼んでください。
    func disconnect()
}

// MARK: - RPCTransportKind

/// 使用するトランスポートの種類
public enum RPCTransportKind: Sendable, Equatable {
    /// MultipeerConnectivity（ローカルネットワーク）
    ///
    /// `serviceType` は Info.plist の `NSBonjourServices` と一致させてください。
    case multipeer(serviceType: String = "ImmersiveRPCKit")
    /// WebSocket（中継サーバー経由）
    ///
    /// - Parameters:
    ///   - url: 中継サーバーの URL（例: `wss://example.com/rpc`）
    ///   - room: 同じ `room` に参加した端末同士だけが通信します
    ///   - authToken: サーバーが参加を認証する場合に送る値（`RELAY_AUTH_TOKEN` など）
    case webSocket(url: URL, room: String = "default", authToken: String? = nil)
    /// 複数のトランスポートを同時に使う（`HybridTransport`）
    ///
    /// 配列の前にあるものほど優先されます。同じ端末に複数の経路で届く場合は、先にある経路で送ります。
    ///
    /// ```swift
    /// .hybrid([.multipeer(serviceType: "MyApp"), .webSocket(url: serverURL, room: "lab")])
    /// ```
    case hybrid([RPCTransportKind])
}

@available(visionOS 26.0, *)
extension RPCTransportKind {
    /// 指定した種類のトランスポートを生成する
    ///
    /// ```swift
    /// let transport = RPCTransportKind.webSocket(url: serverURL, room: "lab").makeTransport(
    ///     sendExchangeDataWrapper: send,
    ///     receiveExchangeDataWrapper: receive,
    ///     peerWrapper: peers
    /// )
    /// transport.start()
    /// ```
    @MainActor
    public func makeTransport(
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        peerWrapper: RPCPeerWrapper
    ) -> any RPCTransport {
        switch self {
        case .multipeer(let serviceType):
            return PeerManager(
                sendExchangeDataWrapper: sendExchangeDataWrapper,
                receiveExchangeDataWrapper: receiveExchangeDataWrapper,
                peerWrapper: peerWrapper,
                serviceType: serviceType
            )
        case .webSocket(let url, let room, let authToken):
            return WebSocketPeerManager(
                url: url,
                room: room,
                sendExchangeDataWrapper: sendExchangeDataWrapper,
                receiveExchangeDataWrapper: receiveExchangeDataWrapper,
                peerWrapper: peerWrapper,
                authToken: authToken
            )
        case .hybrid(let kinds):
            return HybridTransport(
                kinds: kinds,
                sendExchangeDataWrapper: sendExchangeDataWrapper,
                receiveExchangeDataWrapper: receiveExchangeDataWrapper,
                peerWrapper: peerWrapper
            )
        }
    }
}
