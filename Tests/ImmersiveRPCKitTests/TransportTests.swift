//
//  TransportTests.swift
//  ImmersiveRPCKit
//
//  Peer ID のテスト
//

import Foundation
import Testing

@testable import ImmersiveRPCKit

extension ImmersiveRPCKitAllTests {

    // MARK: - RPCPeer

    @Suite struct RPCPeerTests {
        @Test func stableIDIsDeterministicAndPositive() {
            let key = "5D1E6F1A-3C1B-4B7E-9F3A-2D9C8B7A6E5F"
            #expect(RPCPeer.stableID(for: key) == RPCPeer.stableID(for: key))
            #expect(RPCPeer(key: key).id == RPCPeer.stableID(for: key))
            #expect(RPCPeer(key: key).id > 0)
        }

        /// FNV-1a 64bit の既知の値と一致する（端末やプロセスが変わっても同じ値になることの確認）
        @Test func stableIDMatchesKnownValue() {
            // FNV-1a("a") = 0xaf63dc4c8601ec8c → 下位 53 ビット（Server/frame.ts の peerIdForKey と同じ値）
            #expect(RPCPeer.stableID(for: "a") == Int(0x0003_dc4c_8601_ec8c))
        }

        /// JavaScript の数値で誤差なく扱える範囲に収まる
        @Test func stableIDFitsInJavaScriptSafeInteger() {
            let maxSafeInteger = (1 << 53) - 1
            for _ in 0..<1000 {
                #expect(RPCPeer.stableID(for: UUID().uuidString) <= maxSafeInteger)
            }
        }

        @Test func differentKeysProduceDifferentIDs() {
            #expect(RPCPeer(key: "peer-A").id != RPCPeer(key: "peer-B").id)
        }

        @Test func equalityUsesKeyOnly() {
            #expect(RPCPeer(key: "x", displayName: "one") == RPCPeer(key: "x", displayName: "two"))
        }

        @Test @MainActor func wrapperAddIgnoresDuplicatesAndLooksUpByID() {
            let wrapper = RPCPeerWrapper()
            let peer = RPCPeer(key: "dup")
            wrapper.add(peer)
            wrapper.add(RPCPeer(key: "dup", displayName: "again"))
            #expect(wrapper.standby.count == 1)
            #expect(wrapper.peer(for: peer.id) == peer)
            wrapper.remove(key: "dup")
            #expect(wrapper.standby.isEmpty)
        }
    }
}
