//
//  PeerHandshakeTests.swift
//  ImmersiveRPCKit
//

import Foundation
import Testing
@testable import ImmersiveRPCKit

extension ImmersiveRPCKitAllTests {

    @Suite struct PeerHandshakeTests {
        typealias Handshake = PeerHandshake<Int>

        @Test func helloRoundTripsAndIsNotMistakenForRPC() throws {
            let hello = Handshake.hello(secret: "s1")
            #expect(Handshake.secret(fromHello: hello) == "s1")
            #expect(Handshake.secret(fromHello: Data(#"{"id":"x"}"#.utf8)) == nil)
        }

        @Test func firstConnectionForKeyIsAccepted() {
            var h = Handshake()
            let r1 = h.receiveHello(key: "k", secret: "s1", from: 1)
            #expect(r1 == .accept(replacing: nil))
            #expect(h.isAccepted(1, key: "k"))
        }

        @Test func sameSecretReplacesOldConnection() {
            var h = Handshake()
            _ = h.receiveHello(key: "k", secret: "s1", from: 1)
            let r2 = h.receiveHello(key: "k", secret: "s1", from: 2)
            #expect(r2 == .accept(replacing: 1))
            #expect(h.isAccepted(2, key: "k"))
            #expect(!h.isAccepted(1, key: "k"))
            // 置き換えられた古い接続が切れても、新しい接続は残る
            let r3 = h.disconnected(1, key: "k")
            #expect(!r3)
            #expect(h.isAccepted(2, key: "k"))
        }

        @Test func differentSecretCannotTakeOverKey() {
            var h = Handshake()
            _ = h.receiveHello(key: "k", secret: "s1", from: 1)
            let r4 = h.receiveHello(key: "k", secret: "attacker", from: 2)
            #expect(r4 == .reject)
            #expect(h.isAccepted(1, key: "k"))
            #expect(!h.isAccepted(2, key: "k"))
            // 拒否した接続が切れても、本人の接続には影響しない
            let r5 = h.disconnected(2, key: "k")
            #expect(!r5)
        }

        @Test func keyIsFreedAfterDisconnect() {
            var h = Handshake()
            _ = h.receiveHello(key: "k", secret: "s1", from: 1)
            let r6 = h.disconnected(1, key: "k")
            #expect(r6)
            let r7 = h.receiveHello(key: "k", secret: "other", from: 2)
            #expect(r7 == .accept(replacing: nil))
        }
    }
}
