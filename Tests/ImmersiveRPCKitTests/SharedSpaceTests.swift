//
//  SharedSpaceTests.swift
//  ImmersiveRPCKit
//
//  共有空間（現地とリモートの座標のやり取り）のテスト
//

import Foundation
import RealityKit
import Testing
import simd

@testable import ImmersiveRPCKit

/// 平行移動だけの行列
private func translation(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
    var m = matrix_identity_float4x4
    m.columns.3 = SIMD4<Float>(x, y, z, 1)
    return m
}

/// Y 軸まわりの回転 + 平行移動
private func pose(yaw: Float, _ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
    var m = simd_float4x4(simd_quatf(angle: yaw, axis: [0, 1, 0]))
    m.columns.3 = SIMD4<Float>(x, y, z, 1)
    return m
}

private func isClose(_ a: simd_float4x4, _ b: simd_float4x4, tolerance: Float = 1e-4) -> Bool {
    zip(a.floatList.flatMap { $0 }, b.floatList.flatMap { $0 }).allSatisfy { abs($0 - $1) < tolerance }
}

/// 指合わせが完了した直後の状態を作る
private func finishAlignment(
    _ transforms: CoordinateTransforms, myPeerId: Int, otherPeerId: Int, toOther: simd_float4x4
) {
    _ = transforms.initMyPeer(param: .init(peerId: myPeerId))
    _ = transforms.initOtherPeer(param: .init(peerId: otherPeerId))
    // 相手を選んだ時点で、相手から開始時点の共有空間が届いている
    transforms.alignmentSpaces[otherPeerId] = transforms.peerSharedSpaces[otherPeerId] ?? .unaligned
    if transforms.session.isHost {
        transforms.session.affineMatrixAtoB = toOther
    } else {
        transforms.session.affineMatrixBtoA = toOther
    }
    _ = transforms.setAffineMatrix()
}

/// 共有空間の座標で姿勢を broadcast するテスト用 Entity
final class PoseHandler {
    var poses: [simd_float4x4] = []
    /// 受信したときに自端末で続けて実行する処理（受信ハンドラからの入れ子の呼び出しを試す）
    var onPlace: (() -> Void)?
    func place(_ matrix: simd_float4x4) -> RPCResult {
        poses.append(matrix)
        onPlace?()
        return RPCResult()
    }
}

struct PoseEntity: RPCEntity {
    static let codingKey = "testPose"
    typealias UnicastMethod = NoMethod<PoseHandler>

    enum BroadcastMethod: RPCBroadcastMethod {
        typealias Handler = PoseHandler
        case place(PlaceParam)
        struct PlaceParam: Codable { let matrix: simd_float4x4 }

        func execute(on handler: PoseHandler) -> RPCResult {
            switch self {
            case .place(let p): return handler.place(p.matrix)
            }
        }
        enum CodingKeys: CodingKey { case place }
    }
}

extension ImmersiveRPCKitAllTests {

    // MARK: - 共有空間の判定

    @Suite struct SharedSpaceLogicTests {
        let host = 200
        let client = 100

        @Test func startsUnalignedAndRemote() {
            let t = CoordinateTransforms()
            #expect(!t.isAligned)
            #expect(t.mySharedSpace == .unaligned)
            #expect(!t.isColocated(with: 1))
            #expect(t.affineMatrix(to: 1) == nil)
        }

        @Test func clientAdoptsHostSpaceWhenNeitherIsAligned() {
            let toHost = pose(yaw: .pi / 2, 1, 0, 2)
            let c = CoordinateTransforms()
            finishAlignment(c, myPeerId: client, otherPeerId: host, toOther: toHost)
            #expect(c.isAligned)
            #expect(isClose(c.mySharedSpace.toShared, toHost))

            let h = CoordinateTransforms()
            finishAlignment(h, myPeerId: host, otherPeerId: client, toOther: toHost.inverse)
            #expect(h.isAligned)
            #expect(isClose(h.mySharedSpace.toShared, matrix_identity_float4x4))
        }

        @Test func unalignedSideJoinsExistingGroupEvenIfHost() {
            // ホスト側がまだ指合わせしておらず、クライアント側は既存グループにいる
            let clientSpace = SharedSpaceInfo(toShared: translation(5, 0, 0), isAligned: true)
            let toClient = pose(yaw: .pi / 4, 0, 0, 1)

            let h = CoordinateTransforms()
            _ = h.publishSharedSpace(param: .init(peerId: client, space: clientSpace))
            finishAlignment(h, myPeerId: host, otherPeerId: client, toOther: toClient)
            // ホストが合わせる側になる: 自分 → クライアント → 共有空間
            #expect(isClose(h.mySharedSpace.toShared, clientSpace.toShared * toClient))

            let c = CoordinateTransforms()
            c.mySharedSpace = clientSpace
            finishAlignment(c, myPeerId: client, otherPeerId: host, toOther: toClient.inverse)
            // クライアントは既存グループの座標系を保つ
            #expect(isClose(c.mySharedSpace.toShared, clientSpace.toShared))
        }

        @Test func decisionUsesStateAtAlignmentStart() {
            // 指合わせの途中で相手が先に完了して「指合わせ済み」を公開しても、判断は変わらない
            let toHost = translation(0, 0, 3)
            let c = CoordinateTransforms()
            _ = c.initMyPeer(param: .init(peerId: client))
            _ = c.initOtherPeer(param: .init(peerId: host))
            _ = c.announceAlignmentSpace(param: .init(peerId: host, space: .unaligned))
            _ = c.publishSharedSpace(param: .init(peerId: host, space: .init(toShared: matrix_identity_float4x4, isAligned: true)))
            c.session.affineMatrixBtoA = toHost
            _ = c.setAffineMatrix()
            #expect(isClose(c.mySharedSpace.toShared, toHost))
        }

        @Test func bothSidesReachTheSameDecisionFromAnnouncedSpaces() {
            // ホスト（Peer ID が大きい）は未指合わせ、クライアントは既存グループにいる。
            // ホストはクライアントの公開をまだ受け取っていないが、相手を選んだときの通知で同じ判断になる
            let clientSpace = SharedSpaceInfo(toShared: translation(5, 0, 0), isAligned: true)
            let toClient = pose(yaw: .pi / 3, 0, 1, 0)

            let h = CoordinateTransforms()
            _ = h.initMyPeer(param: .init(peerId: host))
            _ = h.initOtherPeer(param: .init(peerId: client))
            #expect(h.peerSharedSpaces[client] == nil)
            _ = h.announceAlignmentSpace(param: .init(peerId: client, space: clientSpace))
            h.session.affineMatrixAtoB = toClient
            #expect(h.setAffineMatrix().success)

            let c = CoordinateTransforms()
            c.mySharedSpace = clientSpace
            _ = c.initMyPeer(param: .init(peerId: client))
            _ = c.initOtherPeer(param: .init(peerId: host))
            _ = c.announceAlignmentSpace(param: .init(peerId: host, space: .unaligned))
            c.session.affineMatrixBtoA = toClient.inverse
            #expect(c.setAffineMatrix().success)

            // ホストだけが合わせ、どちらの共有空間も一致する
            #expect(isClose(h.mySharedSpace.toShared, clientSpace.toShared * toClient))
            #expect(isClose(c.mySharedSpace.toShared, clientSpace.toShared))
        }

        @Test func setAffineMatrixFailsWithoutPartnerAnnouncement() {
            let c = CoordinateTransforms()
            _ = c.initMyPeer(param: .init(peerId: client))
            _ = c.initOtherPeer(param: .init(peerId: host))
            c.session.affineMatrixBtoA = translation(0, 0, 1)
            #expect(!c.setAffineMatrix().success)
            #expect(!c.isAligned)
            #expect(c.affineMatrixs[host] == nil)
        }

        @Test func affineMatrixComposesThroughSharedSpace() throws {
            let me = CoordinateTransforms()
            me.mySharedSpace = SharedSpaceInfo(toShared: translation(1, 0, 0), isAligned: true)
            let remotePeer = 7
            let localPeer = 8
            _ = me.publishSharedSpace(param: .init(peerId: remotePeer, space: .unaligned))
            _ = me.publishSharedSpace(
                param: .init(peerId: localPeer, space: .init(toShared: translation(0, 2, 0), isAligned: true)))

            // リモート: 共有空間の座標をそのまま渡す
            let toRemote = try #require(me.affineMatrix(to: remotePeer))
            #expect(isClose(toRemote, translation(1, 0, 0)))
            // 直接指合わせしていない現地の端末: 共有空間を経由する
            let toLocal = try #require(me.affineMatrix(to: localPeer))
            #expect(isClose(toLocal, translation(1, -2, 0)))
            #expect(!me.isColocated(with: remotePeer))
            #expect(me.isColocated(with: localPeer))

            // 直接指合わせした相手は、その行列を優先する
            me.affineMatrixs[localPeer] = translation(9, 9, 9)
            #expect(me.affineMatrix(to: localPeer) == translation(9, 9, 9))
        }

        @Test func sharedSpacePathEqualsDirectAlignment() throws {
            // A はすでにグループに入っている（toShared が単位行列ではない）
            let a = CoordinateTransforms()
            let b = CoordinateTransforms()
            let aSpace = SharedSpaceInfo(toShared: pose(yaw: 0.7, 3, 0, -1), isAligned: true)
            a.mySharedSpace = aSpace
            b.peerSharedSpaces[2] = aSpace

            // A(2) と B(1) が直接指合わせする。B は A の共有空間に合わせる
            let aToB = pose(yaw: -1.1, 0.4, 0, 2)
            finishAlignment(a, myPeerId: 2, otherPeerId: 1, toOther: aToB)
            finishAlignment(b, myPeerId: 1, otherPeerId: 2, toOther: aToB.inverse)
            #expect(a.mySharedSpace == aSpace)

            // B の座標 → 共有空間 → A の表示 が、直接指合わせした行列と一致する（誤差が重ならない）
            let objectInB = pose(yaw: 0.3, 0.2, 1.2, -0.5)
            let viaShared = a.displayMatrix(fromShared: b.sharedMatrix(fromDisplay: objectInB))
            let direct = try #require(a.affineMatrixs[1]).inverse * objectInB
            #expect(isClose(viaShared, direct, tolerance: 1e-5))
        }

        @Test func leaveSharedSpaceReturnsToRemote() {
            let t = CoordinateTransforms()
            finishAlignment(t, myPeerId: client, otherPeerId: host, toOther: translation(1, 0, 0))
            t.leaveSharedSpace()
            #expect(!t.isAligned)
            #expect(t.affineMatrixs.isEmpty)
        }
    }

    // MARK: - RPCModel 経由のやり取り

    /// 2 台の RPCModel をメモリ上で直結し、共有空間の公開と変換付き送信を確かめる
    @Suite @MainActor struct SharedSpaceRPCTests {
        @MainActor final class Device {
            let send = ExchangeDataWrapper()
            let receive = ExchangeDataWrapper()
            let peers = RPCPeerWrapper()
            let transforms = CoordinateTransforms()
            let poses = PoseHandler()
            let model: RPCModel

            init() {
                model = RPCModel(
                    sendExchangeDataWrapper: send,
                    receiveExchangeDataWrapper: receive,
                    peerWrapper: peers,
                    entities: [
                        RPCEntityRegistration<CoordinateTransformEntity>(handler: transforms),
                        RPCEntityRegistration<PoseEntity>(handler: poses),
                    ]
                )
            }
        }

        /// a の送信を b の受信へ流す（実際のトランスポートと同じく、確認済みの送信元を付ける）
        func pipe(_ a: Device, to b: Device) -> Task<Void, Never> {
            let stream = a.send.stream
            let receive = b.receive
            let sender = a.peers.mine.id
            return Task {
                for await value in stream { receive.setData(value.data, from: sender) }
            }
        }

        func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        @Test func positionsTravelInSharedSpaceCoordinates() async throws {
            let local = Device()
            let remote = Device()
            let pipes = [pipe(local, to: remote), pipe(remote, to: local)]
            defer { pipes.forEach { $0.cancel() } }
            local.peers.add(remote.peers.mine)
            remote.peers.add(local.peers.mine)

            // local は指合わせ済み、remote は共有空間を好きな場所に置いている
            let toShared = pose(yaw: .pi / 2, 1, 0, -2)
            local.transforms.mySharedSpace = SharedSpaceInfo(toShared: toShared, isAligned: true)
            let remotePlacement = pose(yaw: -.pi / 4, 0, 0, -1.5)
            remote.transforms.setPlacement(remotePlacement)

            // 現地 → リモート: 入力を共有空間の座標にして broadcast 1 回で送る（RPC は変換しない）
            let handInLocal = translation(0.5, 1, 0)
            local.model.run(
                syncAll: PoseEntity.request(
                    .place(.init(matrix: local.transforms.sharedMatrix(fromDisplay: handInLocal)))))
            #expect(await waitUntil { remote.poses.poses.count == 1 })
            #expect(isClose(remote.poses.poses[0], toShared * handInLocal))
            // リモートは置き場所の上に表示する
            #expect(isClose(remote.transforms.displayMatrix(fromShared: remote.poses.poses[0]),
                            remotePlacement * toShared * handInLocal))

            // リモート → 現地: 共有空間の座標が、現地では現実空間の位置に戻る
            let objectInShared = translation(0, 0, 1)
            remote.model.run(syncAll: PoseEntity.request(.place(.init(matrix: objectInShared))))
            #expect(await waitUntil { local.poses.poses.count == 2 })
            #expect(isClose(local.transforms.displayMatrix(fromShared: local.poses.poses[1]),
                            toShared.inverse * objectInShared))
        }

        @Test func alignmentChangeIsPublishedAgain() async throws {
            let a = Device()
            let b = Device()
            let pipes = [pipe(a, to: b), pipe(b, to: a)]
            defer { pipes.forEach { $0.cancel() } }
            a.peers.add(b.peers.mine)
            b.peers.add(a.peers.mine)
            a.transforms.connect(to: a.model)
            b.transforms.connect(to: b.model)
            #expect(await waitUntil { b.transforms.peerSharedSpaces[a.peers.mine.id] == .unaligned })

            let space = SharedSpaceInfo(toShared: translation(3, 0, 0), isAligned: true)
            a.transforms.mySharedSpace = space
            #expect(await waitUntil { b.transforms.peerSharedSpaces[a.peers.mine.id] == space })
        }

        @Test func sharedSpaceIsRepublishedPeriodically() async {
            let a = Device()
            let b = Device()
            let pipes = [pipe(a, to: b)]
            defer { pipes.forEach { $0.cancel() } }
            a.peers.add(b.peers.mine)
            a.transforms.sharedSpaceRepublishInterval = .milliseconds(50)
            a.transforms.connect(to: a.model)
            #expect(await waitUntil { b.transforms.peerSharedSpaces[a.peers.mine.id] != nil })

            // 通知を取りこぼしても、次の再通知でそろう
            b.transforms.peerSharedSpaces.removeAll()
            #expect(await waitUntil { b.transforms.peerSharedSpaces[a.peers.mine.id] == .unaligned })
        }

        @Test func cannotOverwriteSomeoneElsesSharedSpace() async {
            let attacker = Device()
            let victim = Device()
            let pipes = [pipe(attacker, to: victim)]
            defer { pipes.forEach { $0.cancel() } }
            attacker.peers.add(victim.peers.mine)

            // 他人の Peer ID を名乗って共有空間を送る
            let someoneElse = 424242
            let fake = SharedSpaceInfo(toShared: translation(9, 9, 9), isAligned: true)
            attacker.model.send(
                CoordinateTransformEntity.request(.publishSharedSpace(.init(peerId: someoneElse, space: fake))))
            // 自分の Peer ID での公開は受け付けられる（届いたことの確認に使う）
            attacker.model.send(
                CoordinateTransformEntity.request(
                    .publishSharedSpace(.init(peerId: attacker.peers.mine.id, space: .unaligned))))
            #expect(await waitUntil { victim.transforms.peerSharedSpaces[attacker.peers.mine.id] != nil })
            #expect(victim.transforms.peerSharedSpaces[someoneElse] == nil)
        }

        @Test func localOnlyMethodsCannotBeCalledRemotely() async {
            let attacker = Device()
            let victim = Device()
            let pipes = [pipe(attacker, to: victim)]
            defer { pipes.forEach { $0.cancel() } }
            attacker.peers.add(victim.peers.mine)

            attacker.model.run(
                remoteOnly: CoordinateTransformEntity.request(
                    .initMyPeer(.init(peerId: 1)), to: victim.peers.mine.id))
            attacker.model.run(
                remoteOnly: CoordinateTransformEntity.request(
                    .initOtherPeer(.init(peerId: 2)), to: victim.peers.mine.id))
            try? await Task.sleep(for: .milliseconds(100))
            #expect(!victim.transforms.session.isMyPeerInitialized)
            #expect(!victim.transforms.session.isOtherPeerInitialized)

            // 自端末での実行はこれまでどおり通る
            victim.model.run(localOnly: CoordinateTransformEntity.localRequest(.initMyPeer(.init(peerId: 1))))
            #expect(victim.transforms.session.isMyPeerInitialized)
        }

        @Test func alignmentControlsCannotBeCalledRemotely() async {
            let attacker = Device()
            let victim = Device()
            let pipes = [pipe(attacker, to: victim)]
            defer { pipes.forEach { $0.cancel() } }
            attacker.peers.add(victim.peers.mine)
            victim.model.run(localOnly: CoordinateTransformEntity.localRequest(.setState(.init(state: .selecting))))

            attacker.model.run(remoteOnly: CoordinateTransformEntity.request(.resetPeer, to: victim.peers.mine.id))
            attacker.model.run(
                remoteOnly: CoordinateTransformEntity.request(.setState(.init(state: .prepared)), to: victim.peers.mine.id))
            attacker.model.run(remoteOnly: CoordinateTransformEntity.request(.setAffineMatrix, to: victim.peers.mine.id))
            try? await Task.sleep(for: .milliseconds(100))
            #expect(victim.transforms.session.state == .selecting)
            #expect(!victim.transforms.isAligned)
        }

        @Test func onlyThePartnerCanRequestOrSendTransforms() async {
            let partner = Device()
            let stranger = Device()
            let me = Device()
            let pipes = [pipe(partner, to: me), pipe(stranger, to: me)]
            defer { pipes.forEach { $0.cancel() } }
            partner.peers.add(me.peers.mine)
            stranger.peers.add(me.peers.mine)
            me.model.run(localOnly: CoordinateTransformEntity.localRequest(.initMyPeer(.init(peerId: me.peers.mine.id))))
            me.model.run(localOnly: CoordinateTransformEntity.localRequest(.initOtherPeer(.init(peerId: partner.peers.mine.id))))
            me.model.run(
                localOnly: CoordinateTransformEntity.localRequest(.setState(.init(state: .getTransformMatrixClient))))

            stranger.model.run(remoteOnly: CoordinateTransformEntity.request(.requestTransform, to: me.peers.mine.id))
            try? await Task.sleep(for: .milliseconds(100))
            #expect(!me.transforms.session.requestedTransform)

            partner.model.run(remoteOnly: CoordinateTransformEntity.request(.requestTransform, to: me.peers.mine.id))
            #expect(await waitUntil { me.transforms.session.requestedTransform })
        }

        @Test func localRunInsideReceivedHandlerIsNotTreatedAsRemote() async {
            let sender = Device()
            let receiver = Device()
            let pipes = [pipe(sender, to: receiver)]
            defer { pipes.forEach { $0.cancel() } }
            sender.peers.add(receiver.peers.mine)
            let model = receiver.model
            var nested: RPCResult?
            receiver.poses.onPlace = {
                nested = model.run(localOnly: CoordinateTransformEntity.localRequest(.initMyPeer(.init(peerId: 5))))
            }

            sender.model.run(syncAll: PoseEntity.request(.place(.init(matrix: matrix_identity_float4x4))))
            #expect(await waitUntil { nested != nil })
            #expect(nested?.success == true)
            #expect(receiver.transforms.session.isMyPeerInitialized)
        }
    }

    // MARK: - 置き場所（CoordinateTransforms）

    @Suite struct PlacementTests {
        @Test func movableOnlyWhileNotAligned() {
            let t = CoordinateTransforms()
            #expect(t.canMovePlacement)
            #expect(t.setPlacement(translation(1, 0, 2)))
            #expect(t.placement == translation(1, 0, 2))

            // 指合わせが済むと原点に戻り、動かせなくなる
            finishAlignment(t, myPeerId: 1, otherPeerId: 2, toOther: translation(0, 0, 1))
            #expect(t.placement == matrix_identity_float4x4)
            #expect(!t.canMovePlacement)
            #expect(!t.setPlacement(translation(5, 0, 0)))
            #expect(t.placement == matrix_identity_float4x4)

            // リモートに戻ると、また動かせる
            t.leaveSharedSpace()
            #expect(t.setPlacement(translation(0, 1, 0)))
        }

        @Test func convertsBetweenSharedAndDisplay() {
            // リモート: 置き場所の上に表示する
            let t = CoordinateTransforms()
            let placement = pose(yaw: .pi / 3, 2, 0, -1)
            t.setPlacement(placement)
            let objectInShared = translation(0.2, 1, 0.5)
            let shown = t.displayMatrix(fromShared: objectInShared)
            #expect(isClose(t.sharedToDisplay, placement))
            #expect(isClose(shown, placement * objectInShared))
            #expect(isClose(t.sharedMatrix(fromDisplay: shown), objectInShared))

            // 指合わせ済み: 共有空間を現実空間に重ねる（toShared の逆）
            let toShared = pose(yaw: 0.5, 1, 0, 0)
            t.mySharedSpace = SharedSpaceInfo(toShared: toShared, isAligned: true)
            #expect(isClose(t.sharedToDisplay, toShared.inverse))
            let handInLocal = translation(0, 1.4, -0.3)
            #expect(isClose(t.sharedMatrix(fromDisplay: handInLocal), toShared * handInLocal))
        }

        @Test func placementIsNotPublished() {
            // 置き場所は表示だけの値なので、他の端末に送る共有空間は変わらない
            let t = CoordinateTransforms()
            var published = 0
            t.sharedSpaceDidChange = { _ in published += 1 }
            t.setPlacement(translation(3, 0, 0))
            #expect(published == 0)
            #expect(t.mySharedSpace == .unaligned)
        }
    }

    // MARK: - SharedSpaceRoot

    @Suite @MainActor struct SharedSpaceRootTests {
        func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        @Test func followsPlacementAndAlignment() async {
            let t = CoordinateTransforms()
            t.setPlacement(translation(1, 0, 0))
            let root = SharedSpaceRoot(coordinateTransforms: t)
            // 作った時点の状態が反映されている
            #expect(root.isMovable)
            #expect(root.entity.components.has(ManipulationComponent.self))
            #expect(root.entity.components[ManipulationComponent.self]?.releaseBehavior == .stay)
            #expect(isClose(root.entity.transform.matrix, translation(1, 0, 0)))

            // 中核の置き場所を変えると、エンティティが追従する
            t.setPlacement(pose(yaw: .pi / 2, 0, 0, 2))
            #expect(await waitUntil { isClose(root.entity.transform.matrix, pose(yaw: .pi / 2, 0, 0, 2)) })

            // 指合わせが済むと、共有空間が現実空間に重なる位置（toShared の逆）に移って固定される
            let toOther = pose(yaw: 0.4, 0, 0, 1)
            finishAlignment(t, myPeerId: 1, otherPeerId: 2, toOther: toOther)
            #expect(await waitUntil { !root.isMovable })
            #expect(!root.entity.components.has(ManipulationComponent.self))
            #expect(!root.entity.components.has(InputTargetComponent.self))
            #expect(isClose(t.mySharedSpace.toShared, toOther))
            #expect(isClose(root.entity.transform.matrix, toOther.inverse))
        }

        @Test func manipulationIsWrittenBackToPlacement() {
            let t = CoordinateTransforms()
            let root = SharedSpaceRoot(coordinateTransforms: t)
            // ハンドルで動かした結果を模して、エンティティを直接動かす
            root.entity.transform = Transform(matrix: translation(0.5, 0, -1))
            root.writeBackEntityTransform()
            #expect(isClose(t.placement, translation(0.5, 0, -1)))
        }

        @Test func handleCanBeOmittedOrReplaced() async {
            let t = CoordinateTransforms()
            let none = SharedSpaceRoot(coordinateTransforms: t, handle: .none)
            #expect(!none.isMovable)
            #expect(none.entity.children.isEmpty)
            // ハンドルがなくても置き場所には追従する
            t.setPlacement(translation(0, 1, 0))
            #expect(await waitUntil { isClose(none.entity.transform.matrix, translation(0, 1, 0)) })

            let custom = Entity()
            let replaced = SharedSpaceRoot(
                coordinateTransforms: t, handle: .custom(custom, collisionShapes: [.generateSphere(radius: 0.1)]))
            #expect(replaced.isMovable)
            #expect(replaced.entity.children.contains(custom))
            #expect(custom.isEnabled)
        }
    }
}
