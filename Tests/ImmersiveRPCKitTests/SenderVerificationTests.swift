//
//  SenderVerificationTests.swift
//  ImmersiveRPCKit
//
//  送信元の確認
//

import Foundation
import Testing

@testable import ImmersiveRPCKit

extension ImmersiveRPCKitAllTests {

    @Suite @MainActor struct SenderVerificationTests {
        final class Device {
            let send = ExchangeDataWrapper()
            let receive = ExchangeDataWrapper()
            let peers = RPCPeerWrapper()
            let handler = MockHandler()
            let model: RPCModel

            init() {
                model = RPCModel(
                    sendExchangeDataWrapper: send,
                    receiveExchangeDataWrapper: receive,
                    peerWrapper: peers,
                    entities: [RPCEntityRegistration<MockEntity>(handler: handler)]
                )
            }
        }

        func waitUntil(timeout: Duration = .seconds(1), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        /// a が送ったデータを 1 件取り出す
        func sentData(by a: Device, _ body: () -> Void) async throws -> Data {
            body()
            return try #require(await nextValue(from: a.send, timeout: .milliseconds(500))).data
        }

        @Test func requestFromTheVerifiedSenderIsExecuted() async throws {
            let a = Device()
            let b = Device()
            let data = try await sentData(by: a) {
                a.model.run(syncAll: MockEntity.request(.ping(.init(message: "hi"))))
            }
            b.receive.setData(data, from: a.peers.mine.id)
            #expect(await waitUntil { b.handler.broadcastMessages == ["hi"] })
        }

        @Test func requestClaimingAnotherPeerIsDropped() async throws {
            let a = Device()
            let b = Device()
            let data = try await sentData(by: a) {
                a.model.run(syncAll: MockEntity.request(.ping(.init(message: "spoofed"))))
            }
            // トランスポートは別の端末から届いたと言っている（中身の peerId は a）
            b.receive.setData(data, from: 12345)
            b.receive.setData(
                try await sentData(by: a) { a.model.run(syncAll: MockEntity.request(.ping(.init(message: "ok")))) },
                from: a.peers.mine.id)
            #expect(await waitUntil { b.handler.broadcastMessages == ["ok"] })
            // 捨てたリクエストにはエラーも返さない
            #expect(await nextValue(from: b.send) == nil)
        }

        @Test func unverifiedTransportStillWorks() async throws {
            // 送信元を確認できないトランスポート（peerId == 0）では、名乗った値を使う
            let a = Device()
            let b = Device()
            let data = try await sentData(by: a) {
                a.model.run(syncAll: MockEntity.request(.ping(.init(message: "legacy"))))
            }
            b.receive.setData(data)
            #expect(await waitUntil { b.handler.broadcastMessages == ["legacy"] })
        }

        @Test func handlersSeeTheVerifiedSender() {
            let t = CoordinateTransforms()
            RPCContext.$senderPeerId.withValue(5) {
                #expect(!t.publishSharedSpace(param: .init(peerId: 6, space: .unaligned)).success)
                #expect(t.publishSharedSpace(param: .init(peerId: 5, space: .unaligned)).success)
            }
            // 自端末での実行では確認しない
            #expect(RPCContext.senderPeerId == nil)
            #expect(t.publishSharedSpace(param: .init(peerId: 6, space: .unaligned)).success)
        }
    }
}
