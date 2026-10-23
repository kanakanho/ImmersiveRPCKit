//
//  NetworkTopologyManager.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/05/16.
//

import Foundation
import Network

/// ネットワーク全体のトポロジー（接続状態）を排他制御・管理するアクター
@available(visionOS 26.0, *)
public actor NetworkTopologyManager {
    public nonisolated let localPeerId: UUID
    public nonisolated let localPriority: Int64

    private var inboundConnections: [UUID: RPCConnection] = [:]
    private var outboundConnections: [UUID: RPCConnection] = [:]
    private var pendingInboundConnections: [NWEndpoint: RPCConnection] = [:]

    private var peerPriorities: [UUID: Int64] = [:]
    private var endpointByPeerId: [UUID: NWEndpoint] = [:]

    public private(set) var isMasterHost: Bool = true

    private var onRoleChanged: ((Bool) -> Void)?
    private var onPeersChanged: (([UUID]) -> Void)?
    private var onReceiveData: ((Data) -> Void)?

    public init(
        localPeerId: UUID = UUID(),
        onRoleChanged: ((Bool) -> Void)? = nil,
        onPeersChanged: (([UUID]) -> Void)? = nil,
        onReceiveData: ((Data) -> Void)? = nil
    ) {
        self.localPeerId = localPeerId
        self.localPriority = Self.priority(from: localPeerId)
        self.peerPriorities[localPeerId] = localPriority
        self.onRoleChanged = onRoleChanged
        self.onPeersChanged = onPeersChanged
        self.onReceiveData = onReceiveData
    }

    private static func priority(from peerId: UUID) -> Int64 {
        var uuid = peerId.uuid
        let value = withUnsafeBytes(of: &uuid) { raw -> UInt64 in
            var result: UInt64 = 0
            for byte in raw.prefix(8) {
                result = (result << 8) | UInt64(byte)
            }
            return result
        }
        return Int64(bitPattern: value)
    }

    /// 他のピアの情報を発見・更新した際に呼び出される
    public func updatePeerPriority(id: UUID, priority: Int64, endpoint: NWEndpoint) {
        guard id != localPeerId else { return }

        peerPriorities[id] = priority
        endpointByPeerId[id] = endpoint

        if let pending = pendingInboundConnections.removeValue(forKey: endpoint) {
            registerInboundConnection(pending, peerId: id)
        } else if pendingInboundConnections.count == 1,
            inboundConnections[id] == nil,
            outboundConnections[id] == nil
        {
            let pending = pendingInboundConnections.values.first
            pendingInboundConnections.removeAll()
            if let pending {
                registerInboundConnection(pending, peerId: id)
            }
        }

        evaluateTopology(targetEndpoint: endpoint, targetPeerId: id)
    }

    /// インバウンド接続を登録する（peerId 解決済みの場合）
    public func registerInboundConnection(_ rpcConnection: RPCConnection, peerId: UUID) {
        inboundConnections[peerId] = rpcConnection
        rpcConnection.setPeerId(peerId)
        notifyPeersChanged()
    }

    /// インバウンド接続を登録する（peerId 未解決）
    public func registerInboundConnection(_ rpcConnection: RPCConnection, endpoint: NWEndpoint) {
        if let peerId = peerId(for: endpoint) {
            registerInboundConnection(rpcConnection, peerId: peerId)
        } else {
            pendingInboundConnections[endpoint] = rpcConnection
        }
    }

    public func registerOutboundConnection(_ rpcConnection: RPCConnection, peerId: UUID) {
        outboundConnections[peerId] = rpcConnection
        rpcConnection.setPeerId(peerId)
        notifyPeersChanged()
    }

    /// 接続が切断された場合のクリーンアップ
    public func handleDisconnect(peerId: UUID?, endpoint: NWEndpoint) {
        if let peerId {
            inboundConnections.removeValue(forKey: peerId)
            outboundConnections.removeValue(forKey: peerId)
            peerPriorities.removeValue(forKey: peerId)
            endpointByPeerId.removeValue(forKey: peerId)
        } else {
            pendingInboundConnections.removeValue(forKey: endpoint)
        }

        evaluateTopology(targetEndpoint: nil, targetPeerId: nil)
        notifyPeersChanged()
    }

    /// メッセージ送信（unicast / broadcast）
    public func send(data: Data, to targetPeerId: UUID?) async {
        if let targetPeerId {
            if let connection = outboundConnections[targetPeerId] ?? inboundConnections[targetPeerId] {
                try? await connection.send(data: data)
            }
            return
        }
        await broadcast(data: data, excluding: nil)
    }

    /// 受信したメッセージを処理する
    public func handleIncoming(data: Data, from originPeerId: UUID?) async {
        if let originPeerId, isMasterHost {
            await broadcast(data: data, excluding: originPeerId)
        }
        onReceiveData?(data)
    }

    // MARK: - Private

    /// 優先度スコアを比較し、動的に役割を決定する
    private func evaluateTopology(targetEndpoint: NWEndpoint?, targetPeerId: UUID?) {
        let higherPeers = peerPriorities.filter { $0.value < localPriority }

        if higherPeers.isEmpty {
            if !isMasterHost {
                isMasterHost = true
                onRoleChanged?(true)
            }
            return
        }

        if isMasterHost {
            isMasterHost = false
            onRoleChanged?(false)
        }

        guard let trueMaster = peerPriorities.min(by: { $0.value < $1.value }) else { return }

        if let endpoint = targetEndpoint, targetPeerId == trueMaster.key {
            initiateOutboundConnection(to: endpoint, peerId: trueMaster.key)
        }
    }

    private func initiateOutboundConnection(to endpoint: NWEndpoint, peerId: UUID) {
        if outboundConnections[peerId] != nil || inboundConnections[peerId] != nil {
            return
        }

        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true

        let connection = NWConnection(to: endpoint, using: parameters)
        let rpcConnection = RPCConnection(connection: connection, peerId: peerId, topologyManager: self)
        outboundConnections[peerId] = rpcConnection
        rpcConnection.start()
        notifyPeersChanged()
    }

    private func broadcast(data: Data, excluding originPeerId: UUID?) async {
        for (peerId, connection) in inboundConnections where peerId != originPeerId {
            try? await connection.send(data: data)
        }
        for (peerId, connection) in outboundConnections where peerId != originPeerId {
            try? await connection.send(data: data)
        }
    }

    private func peerId(for endpoint: NWEndpoint) -> UUID? {
        endpointByPeerId.first(where: { $0.value == endpoint })?.key
    }

    private func notifyPeersChanged() {
        let inboundIds = inboundConnections.keys
        let outboundIds = outboundConnections.keys
        let combined = Set(inboundIds).union(outboundIds)
        let peers = combined.filter { $0 != localPeerId }
        onPeersChanged?(Array(peers))
    }
}
