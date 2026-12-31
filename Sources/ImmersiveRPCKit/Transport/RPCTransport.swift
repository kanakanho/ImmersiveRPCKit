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
@available(visionOS 26.0, *)
@MainActor
public protocol RPCTransport: AnyObject {
    /// 接続を開始する
    func start()
    /// 新しい接続の受け付けを止める
    ///
    /// MultipeerConnectivity では探索だけを止め、確立済みの接続は維持します。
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
}

@available(visionOS 26.0, *)
extension RPCTransportKind {
    /// 指定した種類のトランスポートを生成する
    ///
    /// ```swift
    /// let transport = RPCTransportKind.multipeer(serviceType: "MyApp").makeTransport(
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
        }
    }
}
