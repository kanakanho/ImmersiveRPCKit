//
//  DeliveryTests.swift
//  ImmersiveRPCKit
//
//  送信の信頼性
//

import Foundation
import Testing
import simd

@testable import ImmersiveRPCKit

extension ImmersiveRPCKitAllTests {

    @Suite @MainActor struct DeliveryTests {
        let send = ExchangeDataWrapper()
        let model: RPCModel
        let peers = RPCPeerWrapper()

        init() {
            model = RPCModel(
                sendExchangeDataWrapper: send,
                receiveExchangeDataWrapper: ExchangeDataWrapper(),
                peerWrapper: peers,
                entities: [
                    RPCEntityRegistration<MockEntity>(handler: MockHandler())
                ]
            )
        }

        @Test func defaultsToReliable() async throws {
            model.run(syncAll: MockEntity.request(.ping(.init(message: "a"))))
            #expect(try #require(await nextValue(from: send)).delivery == .reliable)
        }

        @Test func broadcastAndUnicastCanBeUnreliable() async throws {
            model.run(syncAll: MockEntity.request(.ping(.init(message: "a"))).delivery(.unreliable))
            #expect(try #require(await nextValue(from: send)).delivery == .unreliable)

            model.run(remoteOnly: MockEntity.request(.setValue(.init(value: 1)), to: 5).delivery(.unreliable))
            let unicast = try #require(await nextValue(from: send))
            #expect(unicast.delivery == .unreliable)
            #expect(unicast.peerId == 5)
        }

        @Test func toEachKeepsDelivery() async throws {
            let request = MockEntity.request(.setValue(.init(value: 1)), to: 0).delivery(.unreliable)
            model.run(remoteOnly: request, toEach: .peers([3, 4]))
            for expected in [3, 4] {
                let value = try #require(await nextValue(from: send))
                #expect(value.peerId == expected)
                #expect(value.delivery == .unreliable)
            }
        }

        @Test func transformingCanBeUnreliable() async throws {
            model.methodRegistry.register(SpatialEntity.self, handler: SpatialHandler())
            model.run(
                transforming: .peer(9), SpatialEntity.self, .move(.init(matrix: matrix_identity_float4x4)),
                delivery: .unreliable
            ) { _ in matrix_identity_float4x4 }
            #expect(try #require(await nextValue(from: send)).delivery == .unreliable)
        }
    }
}
