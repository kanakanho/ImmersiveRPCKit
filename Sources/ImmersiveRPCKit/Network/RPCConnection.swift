//
//  RPCConnection.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/05/16.
//

import Foundation
import Network

@available(visionOS 26.0, *)
public final class RPCConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let topologyManager: NetworkTopologyManager
    private let endpoint: NWEndpoint

    private var peerId: UUID?

    public init(connection: NWConnection, peerId: UUID?, topologyManager: NetworkTopologyManager) {
        self.connection = connection
        self.peerId = peerId
        self.topologyManager = topologyManager
        self.endpoint = connection.endpoint
    }

    public func setPeerId(_ peerId: UUID) {
        self.peerId = peerId
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.startReceiveLoop()
            case .failed, .cancelled:
                self?.handleFailure()
            default:
                break
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
    }

    /// メッセージ送信（4バイトの長さヘッダーを付与して Big Endian パッキング）
    public func send(data: Data) async throws {
        var packet = Data()
        var length = UInt32(data.count).bigEndian
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        packet.append(data)

        return try await withCheckedThrowingContinuation { continuation in
            connection.send(content: packet, completion: .contentProcessed { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func startReceiveLoop() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] content, _, _, error in
            guard let self, error == nil, let content, content.count == 4 else {
                self?.handleFailure()
                return
            }

            let length = content.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            guard length > 0 else {
                self.startReceiveLoop()
                return
            }

            self.connection.receive(
                minimumIncompleteLength: Int(length),
                maximumLength: Int(length)
            ) { payload, _, _, error in
                guard error == nil, let payload else {
                    self.handleFailure()
                    return
                }

                Task {
                    await self.topologyManager.handleIncoming(data: payload, from: self.peerId)
                }

                self.startReceiveLoop()
            }
        }
    }

    private func handleFailure() {
        connection.cancel()
        Task {
            await topologyManager.handleDisconnect(peerId: peerId, endpoint: endpoint)
        }
    }
}
