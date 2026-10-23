//
//  RPCNetworkManager.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/05/16.
//

import Foundation

/// Network.framework + Bonjour を使った RPC 送受信マネージャ
@available(visionOS 26.0, *)
@MainActor
public final class RPCNetworkManager {
    private let sendExchangeDataWrapper: ExchangeDataWrapper
    private let receiveExchangeDataWrapper: ExchangeDataWrapper
    private var sendStreamTask: Task<Void, Never>?

    public let peerDirectory: PeerDirectory

    private let topologyManager: NetworkTopologyManager
    private let server: RPCServer
    private let browser: RPCBrowser

    public init(
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        serviceType: String = "immersiverpc",
        onRoleChanged: (@Sendable (Bool) -> Void)? = nil
    ) {
        self.sendExchangeDataWrapper = sendExchangeDataWrapper
        self.receiveExchangeDataWrapper = receiveExchangeDataWrapper

        let directory = PeerDirectory()
        self.peerDirectory = directory

        let topology = NetworkTopologyManager(
            localPeerId: directory.localPeerId,
            onRoleChanged: onRoleChanged,
            onPeersChanged: { @Sendable [weak directory] peerIds in
                Task { @MainActor in
                    directory?.setConnectedPeerIds(peerIds)
                }
            },
            onReceiveData: { @Sendable [weak receiveExchangeDataWrapper] data in
                Task { @MainActor in
                    receiveExchangeDataWrapper?.setData(data)
                }
            }
        )
        self.topologyManager = topology

        self.server = RPCServer(
            topologyManager: topology,
            serviceType: serviceType,
            localPeerId: directory.localPeerId,
            localPriority: topology.localPriority
        )
        self.browser = RPCBrowser(topologyManager: topology, serviceType: serviceType)

        startSendStreamListener()
    }

    deinit {
        sendStreamTask?.cancel()
    }

    public func start() throws {
        try server.start()
        browser.start()
    }

    public func stop() {
        server.stop()
        browser.stop()
    }

    private func startSendStreamListener() {
        sendStreamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await value in self.sendExchangeDataWrapper.stream {
                if Task.isCancelled {
                    break
                }
                await self.sendExchangeDataDidChange(value)
            }
        }
    }

    private func sendExchangeDataDidChange(_ exchangeData: ExchangeData) async {
        await topologyManager.send(data: exchangeData.data, to: exchangeData.targetPeerId)
    }
}
