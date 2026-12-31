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

// MARK: - HybridTransport

/// 何もしないトランスポート（HybridTransport の振り分けだけを検証するため）
@MainActor
final class FakeTransport: RPCTransport {
    var startCount = 0
    var stopCount = 0
    var disconnectCount = 0
    let peers: RPCPeerWrapper
    init(peers: RPCPeerWrapper) { self.peers = peers }
    func start() { startCount += 1 }
    func stop() { stopCount += 1 }
    func disconnect() {
        disconnectCount += 1
        peers.removeAll()
    }
}

extension ImmersiveRPCKitAllTests {

    @Suite @MainActor struct HybridTransportTests {
        let send = ExchangeDataWrapper()
        let receive = ExchangeDataWrapper()
        let peers = RPCPeerWrapper()
        let hybrid: HybridTransport
        let a = RPCPeer(key: "A")
        let b = RPCPeer(key: "B")
        let c = RPCPeer(key: "C")

        init() {
            hybrid = HybridTransport(
                kinds: [.multipeer(), .webSocket(url: URL(string: "ws://example.invalid")!)],
                sendExchangeDataWrapper: send,
                receiveExchangeDataWrapper: receive,
                peerWrapper: peers,
                makeTransport: { _, _, _, routePeers in FakeTransport(peers: routePeers) }
            )
        }

        var local: HybridTransport.Route { hybrid.routes[0] }
        var remote: HybridTransport.Route { hybrid.routes[1] }

        @Test func routesShareMyIdentity() {
            #expect(local.peers.mine == peers.mine)
            #expect(remote.peers.mine == peers.mine)
        }

        @Test func standbyIsMergedWithoutDuplicates() {
            local.peers.add(a)
            local.peers.add(b)
            remote.peers.add(b)
            remote.peers.add(c)
            #expect(peers.standby.map(\.key) == ["A", "B", "C"])

            // 片方の経路から消えても、もう片方で見えていれば残る
            local.peers.remove(b)
            #expect(peers.standby.map(\.key) == ["A", "B", "C"])
            remote.peers.remove(b)
            #expect(peers.standby.map(\.key) == ["A", "C"])
        }

        @Test func unicastUsesHigherPriorityRoute() async throws {
            local.peers.add(b)
            remote.peers.add(b)
            remote.peers.add(c)

            send.setData(Data("to-b".utf8), to: b.id)
            send.setData(Data("to-c".utf8), to: c.id)
            let viaLocal = try #require(await nextValue(from: local.send, timeout: .milliseconds(500)))
            #expect(viaLocal.peerId == b.id)
            #expect(hybrid.route(for: b.id)?.kind == .multipeer())

            // リモート経路に最初に届くのが C 宛てなら、B 宛てはリモートに流れていない
            let viaRemote = try #require(await nextValue(from: remote.send, timeout: .milliseconds(500)))
            #expect(viaRemote.peerId == c.id)
            #expect(String(decoding: viaRemote.data, as: UTF8.self) == "to-c")
            #expect(hybrid.route(for: c.id)?.kind == .webSocket(url: URL(string: "ws://example.invalid")!))
        }

        @Test func broadcastReachesEachPeerOnce() async throws {
            local.peers.add(a)
            local.peers.add(b)
            remote.peers.add(b)
            remote.peers.add(c)

            send.setData(Data("all".utf8))
            // ローカルは全員へ broadcast、リモートはローカルで届かない C にだけ unicast
            let viaLocal = try #require(await nextValue(from: local.send, timeout: .milliseconds(500)))
            #expect(viaLocal.peerId == 0)
            let viaRemote = try #require(await nextValue(from: remote.send, timeout: .milliseconds(500)))
            #expect(viaRemote.peerId == c.id)
            #expect(await nextValue(from: remote.send) == nil)
        }

        @Test func receivedDataFromAnyRouteIsForwarded() async throws {
            remote.receive.setData(Data("hello".utf8), from: c.id)
            let received = try #require(await nextValue(from: receive, timeout: .milliseconds(500)))
            #expect(String(decoding: received.data, as: UTF8.self) == "hello")
            // 経路が確認した送信元はそのまま渡す
            #expect(received.peerId == c.id)
        }

        @Test func deliveryIsForwardedToRoutes() async throws {
            local.peers.add(a)
            remote.peers.add(c)
            send.setData(Data("x".utf8), to: a.id, delivery: .unreliable)
            #expect(try #require(await nextValue(from: local.send, timeout: .milliseconds(500))).delivery == .unreliable)

            // broadcast を経路ごとに unicast に分けても保たれる
            local.peers.remove(a)
            local.peers.add(b)
            remote.peers.add(b)
            send.setData(Data("y".utf8), delivery: .unreliable)
            #expect(try #require(await nextValue(from: local.send, timeout: .milliseconds(500))).delivery == .unreliable)
            #expect(try #require(await nextValue(from: remote.send, timeout: .milliseconds(500))).delivery == .unreliable)
        }

        @Test func lifecycleIsForwardedToEveryRoute() throws {
            local.peers.add(a)
            remote.peers.add(c)
            hybrid.start()
            hybrid.stop()
            hybrid.disconnect()
            for route in hybrid.routes {
                let fake = try #require(route.transport as? FakeTransport)
                #expect(fake.startCount == 1)
                #expect(fake.stopCount == 1)
                #expect(fake.disconnectCount == 1)
            }
            #expect(peers.standby.isEmpty)
        }
    }

    /// 2 つの room を別経路とみなして、HybridTransport を中継サーバー経由で動かす
    @Suite(.enabled(if: ProcessInfo.processInfo.environment["RELAY_URL"] != nil))
    @MainActor struct HybridTransportIntegrationTests {
        @MainActor final class Device {
            let handler = MockHandler()
            let peers = RPCPeerWrapper()
            let model: RPCModel
            let transport: any RPCTransport

            init(_ kind: RPCTransportKind) {
                let send = ExchangeDataWrapper()
                let receive = ExchangeDataWrapper()
                model = RPCModel(
                    sendExchangeDataWrapper: send,
                    receiveExchangeDataWrapper: receive,
                    peerWrapper: peers,
                    entities: [RPCEntityRegistration<MockEntity>(handler: handler)]
                )
                transport = kind.makeTransport(
                    sendExchangeDataWrapper: send, receiveExchangeDataWrapper: receive, peerWrapper: peers)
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

        @Test func mixedRoutesDeliverOncePerPeer() async throws {
            let url = try #require(URL(string: ProcessInfo.processInfo.environment["RELAY_URL"] ?? ""))
            let id = UUID().uuidString
            let roomX = RPCTransportKind.webSocket(url: url, room: "x-\(id)")
            let roomY = RPCTransportKind.webSocket(url: url, room: "y-\(id)")

            let hub = Device(.hybrid([roomX, roomY]))  // 両方の経路を持つ
            let onlyX = Device(roomX)
            let onlyY = Device(roomY)
            let both = Device(.hybrid([roomX, roomY]))  // hub からは 2 経路で見える
            for device in [hub, onlyX, onlyY, both] { device.transport.start() }

            let expected = Set([onlyX, onlyY, both].map(\.peers.mine.key))
            #expect(await waitUntil { Set(hub.peers.standby.map(\.key)) == expected })
            #expect(hub.peers.standby.count == 3)

            hub.model.run(syncAll: MockEntity.request(.ping(.init(message: "hi"))))
            #expect(await waitUntil { [onlyX, onlyY, both].allSatisfy { $0.handler.broadcastMessages == ["hi"] } })
            // 重複して届かないことを確認するため少し待つ
            try await Task.sleep(for: .milliseconds(300))
            #expect([onlyX, onlyY, both].allSatisfy { $0.handler.broadcastMessages == ["hi"] })

            // 片方からの unicast も届く
            onlyY.model.run(remoteOnly: MockEntity.request(.setValue(.init(value: 7)), to: hub.peers.mine.id))
            #expect(await waitUntil { hub.handler.unicastValues == [7] })

            for device in [hub, onlyX, onlyY, both] { device.transport.disconnect() }
            #expect(hub.peers.standby.isEmpty)
        }
    }
}
