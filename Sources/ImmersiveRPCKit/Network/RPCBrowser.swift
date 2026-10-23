//
//  RPCBrowser.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/05/16.
//

import Foundation
import Network

@available(visionOS 26.0, *)
public final class RPCBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let topologyManager: NetworkTopologyManager
    private let serviceType: String

    private var knownPeers: [UUID: NWEndpoint] = [:]

    public init(topologyManager: NetworkTopologyManager, serviceType: String) {
        self.topologyManager = topologyManager
        self.serviceType = serviceType
    }

    public func start() {
        let descriptor = NWBrowser.Descriptor.bonjour(type: "_\(serviceType)._tcp", domain: "local.")
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true

        let browser = NWBrowser(for: descriptor, using: parameters)

        let topologyManager = self.topologyManager
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }

            var currentPeers: [UUID: NWEndpoint] = [:]

            for result in results {
                let metadata = result.metadata
                var txtRecord: [String: String] = [:]
                if case let .bonjour(bonjour) = metadata {
                    txtRecord = Self.parseTXTRecord(bonjour)
                } else {
                    print("RPCBrowser non-bonjour result: \(result.endpoint)")
                }

                if txtRecord.isEmpty {
                    print("RPCBrowser txtRecord empty for endpoint: \(result.endpoint)")
                }

                guard let peerId = Self.peerId(from: result.endpoint, txtRecord: txtRecord) else {
                    print("RPCBrowser missing peerId for endpoint: \(result.endpoint), txtRecord: \(txtRecord)")
                    continue
                }
                let priority = Self.priority(from: txtRecord) ?? Self.fallbackPriority(from: peerId)
                if txtRecord["priority"] == nil {
                    print("RPCBrowser using fallback priority for peerId: \(peerId)")
                }

                currentPeers[peerId] = result.endpoint

                Task {
                    await topologyManager.updatePeerPriority(
                        id: peerId,
                        priority: priority,
                        endpoint: result.endpoint
                    )
                }
            }

            let removed = Set(self.knownPeers.keys).subtracting(currentPeers.keys)
            for peerId in removed {
                if let endpoint = self.knownPeers[peerId] {
                    Task {
                        await topologyManager.handleDisconnect(peerId: peerId, endpoint: endpoint)
                    }
                }
            }

            self.knownPeers = currentPeers
        }

        browser.start(queue: .main)
        self.browser = browser
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        knownPeers.removeAll()
    }

    private static func parseTXTRecord(_ record: NWTXTRecord) -> [String: String] {
        let dict = NetService.dictionary(fromTXTRecord: record.data)
        var result: [String: String] = [:]
        for (key, value) in dict {
            if let string = String(data: value, encoding: .utf8) {
                result[key] = string
            }
        }
        return result
    }

    private static func priority(from txtRecord: [String: String]) -> Int64? {
        guard let priorityStr = txtRecord["priority"] else { return nil }
        return Int64(priorityStr)
    }

    private static func peerId(from endpoint: NWEndpoint, txtRecord: [String: String]) -> UUID? {
        if let explicit = txtRecord["peer_id"], let uuid = UUID(uuidString: explicit) {
            return uuid
        }
        if case let .service(name, _, _, _) = endpoint {
            return UUID(uuidString: name)
        }
        return nil
    }

    private static func fallbackPriority(from peerId: UUID) -> Int64 {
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
