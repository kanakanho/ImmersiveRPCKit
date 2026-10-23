//
//  PeerDirectory.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/05/16.
//

import Foundation
import Observation

/// 接続済みの Peer を管理するディレクトリ
@available(visionOS 26.0, *)
@MainActor
@Observable
public final class PeerDirectory {
    /// 自端末の Peer ID
    public let localPeerId: UUID
    /// 接続済みの Peer ID 一覧（自端末は含まない）
    public private(set) var connectedPeerIds: [UUID]

    public init(localPeerId: UUID = UUID()) {
        self.localPeerId = localPeerId
        self.connectedPeerIds = []
    }

    public func setConnectedPeerIds(_ peerIds: [UUID]) {
        connectedPeerIds = peerIds.sorted { $0.uuidString < $1.uuidString }
    }
}
