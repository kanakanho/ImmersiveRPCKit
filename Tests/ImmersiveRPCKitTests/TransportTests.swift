//
//  TransportTests.swift
//  ImmersiveRPCKit
//
//  Peer ID とトランスポート（WebSocket）のテスト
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

    // MARK: - WebSocket wire format

    @Suite struct WireEnvelopeTests {
        @Test func joinEncodesWithoutNilFields() throws {
            let envelope = WireEnvelope(
                type: .join, room: "lab", peer: WirePeer(key: "K", displayName: "Name"))
            let object = try #require(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(envelope)) as? [String: Any])
            #expect(Set(object.keys) == ["type", "room", "peer"])
            #expect(object["type"] as? String == "join")
        }

        @Test func decodesServerMessages() throws {
            let welcome = try JSONDecoder().decode(
                WireEnvelope.self,
                from: Data(#"{"type":"welcome","you":{"key":"B","displayName":"b","id":2},"peers":[{"key":"A","displayName":"a","id":1}]}"#.utf8))
            #expect(welcome.type == .welcome)
            #expect(welcome.you == WirePeer(key: "B", displayName: "b", id: 2))
            #expect(welcome.peers == [WirePeer(key: "A", displayName: "a", id: 1)])

            let left = try JSONDecoder().decode(
                WireEnvelope.self, from: Data(#"{"type":"peerLeft","key":"A","id":1}"#.utf8))
            #expect(left.key == "A")
            #expect(left.id == 1)
        }

        /// Server/frame.ts の encodeFrame と同じバイト列になる
        @Test func frameLayoutMatchesTypeScript() {
            let peerId = RPCPeer.stableID(for: "a")  // 0x0003_dc4c_8601_ec8c
            let frame = WireFrame(kind: .send, peerId: peerId, payload: Data("{}".utf8))
            #expect([UInt8](frame.encoded()) == [0x01, 0x00, 0x03, 0xdc, 0x4c, 0x86, 0x01, 0xec, 0x8c, 0x7b, 0x7d])
            #expect(WireFrame(kind: .send, peerId: 0, payload: Data()).encoded().count == WireFrame.headerLength)
        }

        @Test func frameRoundTripsAndRejectsMalformedData() throws {
            let payload = Data(#"{"id":"x"}"#.utf8)
            let frame = WireFrame(kind: .deliver, peerId: (1 << 53) - 1, payload: payload)
            let decoded = try #require(WireFrame(decoding: frame.encoded()))
            #expect(decoded == frame)

            // Data のスライス（先頭が 0 でない）からも読める
            let sliced = (Data([0xaa]) + frame.encoded()).dropFirst()
            #expect(WireFrame(decoding: sliced) == frame)

            #expect(WireFrame(decoding: Data(count: 8)) == nil)
            #expect(WireFrame(decoding: Data([0x09, 0, 0, 0, 0, 0, 0, 0, 0])) == nil)
            #expect(WireFrame(decoding: Data([0x02, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff])) == nil)
        }
    }

    // MARK: - WebSocket 結合テスト

    /// 中継サーバー（`Server/`）を起動し、`TEST_RUNNER_RELAY_URL` を渡したときだけ実行する
    ///
    /// ```
    /// (cd Server && npm start)
    /// TEST_RUNNER_RELAY_URL=ws://127.0.0.1:8080 xcodebuild test ...
    /// ```
    @Suite(.enabled(if: ProcessInfo.processInfo.environment["RELAY_URL"] != nil))
    @MainActor struct WebSocketIntegrationTests {
        @MainActor struct Device {
            let handler = MockHandler()
            let peers: RPCPeerWrapper
            let model: RPCModel
            let transport: WebSocketPeerManager

            init(url: URL, room: String, impersonating other: RPCPeerWrapper? = nil) {
                let send = ExchangeDataWrapper()
                let receive = ExchangeDataWrapper()
                let peers = other.map { RPCPeerWrapper(impersonating: $0) } ?? RPCPeerWrapper()
                self.peers = peers
                model = RPCModel(
                    sendExchangeDataWrapper: send,
                    receiveExchangeDataWrapper: receive,
                    peerWrapper: peers,
                    entities: [RPCEntityRegistration<MockEntity>(handler: handler)]
                )
                transport = WebSocketPeerManager(
                    url: url, room: room,
                    sendExchangeDataWrapper: send,
                    receiveExchangeDataWrapper: receive,
                    peerWrapper: peers
                )
            }
        }

        func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return condition()
        }

        @Test func sameKeyWithoutResumeTokenCannotTakeOver() async throws {
            let url = try #require(URL(string: ProcessInfo.processInfo.environment["RELAY_URL"] ?? ""))
            let room = "test-\(UUID().uuidString)"
            let a = Device(url: url, room: room)
            let b = Device(url: url, room: room)
            a.transport.start()
            b.transport.start()
            #expect(await waitUntil { a.peers.standby.count == 1 && b.peers.standby.count == 1 })
            #expect(b.transport.resumeToken != nil)

            // b と同じ key を使う別の端末（b の resumeToken は知らない）
            let impostor = Device(url: url, room: room, impersonating: b.peers)
            impostor.transport.start()
            defer { impostor.transport.disconnect() }
            try await Task.sleep(for: .milliseconds(300))
            #expect(impostor.transport.state != .connected)

            // 本物の b は切断されず、b 宛てのメッセージは b に届く
            a.model.run(remoteOnly: MockEntity.request(.setValue(.init(value: 7)), to: b.peers.mine.id))
            #expect(await waitUntil { b.handler.unicastValues == [7] })
            #expect(impostor.handler.unicastValues.isEmpty)
            #expect(b.transport.state == .connected)
            a.transport.disconnect()
            b.transport.disconnect()
        }

        @Test func reconnectsAfterDisconnectWhileServerStillHoldsOldConnection() async throws {
            let url = try #require(URL(string: ProcessInfo.processInfo.environment["RELAY_URL"] ?? ""))
            let room = "test-\(UUID().uuidString)"
            let a = Device(url: url, room: room)
            let b = Device(url: url, room: room)
            a.transport.start()
            b.transport.start()
            #expect(await waitUntil { a.peers.standby.count == 1 && b.peers.standby.count == 1 })
            let token = try #require(b.transport.resumeToken)

            // 切断しても再接続用トークンは残り、作り直した WebSocketPeerManager にも引き継がれる
            b.transport.disconnect()
            #expect(b.transport.resumeToken == token)
            let rebuilt = WebSocketPeerManager(
                url: url, room: room,
                sendExchangeDataWrapper: ExchangeDataWrapper(), receiveExchangeDataWrapper: ExchangeDataWrapper(),
                peerWrapper: b.peers)
            #expect(rebuilt.resumeToken == token)
            rebuilt.start()
            #expect(await waitUntil { rebuilt.state == .connected })
            rebuilt.disconnect()
            a.transport.disconnect()
        }

        @Test func broadcastUnicastAndLeave() async throws {
            let url = try #require(URL(string: ProcessInfo.processInfo.environment["RELAY_URL"] ?? ""))
            let room = "test-\(UUID().uuidString)"
            let a = Device(url: url, room: room)
            let b = Device(url: url, room: room)
            a.transport.start()
            b.transport.start()

            #expect(await waitUntil { a.peers.standby.map(\.key) == [b.peers.mine.key] })
            #expect(await waitUntil { b.peers.standby.map(\.key) == [a.peers.mine.key] })
            #expect(a.transport.state == .connected)

            // broadcast
            a.model.run(syncAll: MockEntity.request(.ping(.init(message: "hello"))))
            #expect(await waitUntil { b.handler.broadcastMessages == ["hello"] })
            #expect(a.handler.broadcastMessages == ["hello"])

            // unicast（宛先は両端末で同じ値になる RPCPeer.id）
            b.model.run(remoteOnly: MockEntity.request(.setValue(.init(value: 42)), to: a.peers.mine.id))
            #expect(await waitUntil { a.handler.unicastValues == [42] })
            #expect(b.handler.unicastValues.isEmpty)

            // 切断すると相手の standby から消える
            b.transport.disconnect()
            #expect(b.transport.state == .disconnected)
            #expect(b.peers.standby.isEmpty)
            #expect(await waitUntil { a.peers.standby.isEmpty })

            a.transport.disconnect()
        }
    }
}
