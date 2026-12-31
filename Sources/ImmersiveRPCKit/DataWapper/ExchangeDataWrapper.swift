//
//  ExchangeData.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

import Foundation

/// 送信の信頼性
public enum RPCDelivery: Sendable, Equatable {
    /// 確実に、送った順に届ける（既定）
    case reliable
    /// 届かなくても再送しない。手の位置など、次の値ですぐ上書きされる高頻度の更新向け
    ///
    /// MultipeerConnectivity でだけ効きます。WebSocket は常に確実に届けます。
    case unreliable
}

public struct ExchangeData: Sendable {
    public var data: Data
    /// Peer の ID（`RPCPeer.id`）
    ///
    /// - 送信するデータ: 送信先。0 は全 Peer への broadcast
    /// - 受信したデータ: トランスポートが確認した送信元。0 は不明（送信元を確認できないトランスポート）
    public var peerId: Int
    /// 送信の信頼性（送信するデータでだけ使う）
    public var delivery: RPCDelivery

    public init(data: Data, peerId: Int, delivery: RPCDelivery = .reliable) {
        self.data = data
        self.peerId = peerId
        self.delivery = delivery
    }

    @available(*, deprecated, renamed: "peerId")
    public var mcPeerId: Int {
        get { peerId }
        set { peerId = newValue }
    }
}

/// 送受信データの AsyncStream ラッパー
public final class ExchangeDataWrapper: Sendable {
    /// 全送受信データを順序保証で配信する AsyncStream
    public let stream: AsyncStream<ExchangeData>
    private let continuation: AsyncStream<ExchangeData>.Continuation

    public init() {
        (stream, continuation) = AsyncStream<ExchangeData>.makeStream()
    }

    deinit {
        continuation.finish()
    }

    public func send(_ exchangeData: ExchangeData) {
        continuation.yield(exchangeData)
    }

    /// 全 Peer へ送るデータ（または送信元が不明な受信データ）を流す
    public func setData(_ data: Data, delivery: RPCDelivery = .reliable) {
        continuation.yield(ExchangeData(data: data, peerId: 0, delivery: delivery))
    }

    /// 指定した Peer へ送るデータを流す
    public func setData(_ data: Data, to peerId: Int, delivery: RPCDelivery = .reliable) {
        continuation.yield(ExchangeData(data: data, peerId: peerId, delivery: delivery))
    }

    /// 受信したデータを、トランスポートが確認した送信元と一緒に流す
    public func setData(_ data: Data, from senderPeerId: Int) {
        continuation.yield(ExchangeData(data: data, peerId: senderPeerId))
    }
}
