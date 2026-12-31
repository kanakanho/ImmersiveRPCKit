//
//  ExchangeData.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

import Foundation

public struct ExchangeData: Sendable {
    public var data: Data
    /// Peer の ID（`RPCPeer.id`）
    ///
    /// 送信するデータでは送信先。0 は全 Peer への broadcast
    public var peerId: Int

    public init(data: Data, peerId: Int) {
        self.data = data
        self.peerId = peerId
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

    /// 全 Peer へ送るデータ（または受信したデータ）を流す
    public func setData(_ data: Data) {
        continuation.yield(ExchangeData(data: data, peerId: 0))
    }

    /// 指定した Peer へ送るデータを流す
    public func setData(_ data: Data, to peerId: Int) {
        continuation.yield(ExchangeData(data: data, peerId: peerId))
    }
}
