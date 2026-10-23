//
//  RPCServer.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/05/16.
//

import Foundation
import Network

@available(visionOS 26.0, *)
public final class RPCServer {
    private var listener: NWListener?
    private let topologyManager: NetworkTopologyManager
    private let serviceType: String
    private let localPeerId: UUID
    private let localPriority: Int64

    public init(
        topologyManager: NetworkTopologyManager,
        serviceType: String,
        localPeerId: UUID,
        localPriority: Int64
    ) {
        self.topologyManager = topologyManager
        self.serviceType = serviceType
        self.localPeerId = localPeerId
        self.localPriority = localPriority
    }

    public func start() throws {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true

        let listener = try NWListener(using: parameters)

        listener.service = NWListener.Service(
            name: localPeerId.uuidString,
            type: "_\(serviceType)._tcp",
            domain: "local.",
            txtRecord: [
                "peer_id": localPeerId.uuidString,
                "priority": String(localPriority),
            ].toTXTRecordData()
        )

        let topologyManager = self.topologyManager
        listener.newConnectionHandler = { newConnection in
            let rpcConnection = RPCConnection(connection: newConnection, peerId: nil, topologyManager: topologyManager)
            Task {
                await topologyManager.registerInboundConnection(rpcConnection, endpoint: newConnection.endpoint)
                rpcConnection.start()
            }
        }

        listener.start(queue: .main)
        self.listener = listener
    }

    public func stop() {
        listener?.cancel()
        listener = nil
    }

    private static func normalizeServiceType(_ serviceType: String) -> String {
        var normalized = serviceType.lowercased()
        if normalized.hasPrefix("_") {
            normalized.removeFirst()
        }
        if normalized.hasSuffix("._tcp") {
            normalized = String(normalized.dropLast("._tcp".count))
        }
        return normalized
    }
}

extension Dictionary where Key == String, Value == String {
    fileprivate func toTXTRecordData() -> Data {
        var txtData = Data()
        for (key, value) in self {
            let string = "\(key)=\(value)"
            if let stringData = string.data(using: .utf8), stringData.count <= 255 {
                txtData.append(UInt8(stringData.count))
                txtData.append(stringData)
            }
        }
        return txtData
    }
}
