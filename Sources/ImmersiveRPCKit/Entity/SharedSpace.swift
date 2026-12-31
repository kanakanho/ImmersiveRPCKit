//
//  SharedSpace.swift
//  ImmersiveRPCKit
//
//  全端末で共通の座標系（共有空間）
//

import Foundation
import simd

// MARK: - SharedSpaceInfo

/// 端末と共有空間の関係
///
/// 全端末は 1 つの「共有空間」を基準に位置をやり取りします。
/// RPC で送る座標は常に共有空間の座標で、変換するのは表示（`sharedToDisplay`）と入力（`sharedMatrix(fromDisplay:)`）の境界だけです。
/// - 指合わせ済みの端末（現地）: 現実空間の位置が揃うように、自分の座標と共有空間の変換が決まる
/// - 指合わせしていない端末（リモート）: 自分のコンテンツ座標がそのまま共有空間になる。
///   表示する場所は `CoordinateTransforms.placement` で自由に動かせる
public struct SharedSpaceInfo: Codable, Sendable, Equatable {
    /// 自端末のコンテンツ座標 → 共有空間 の変換
    public var toShared: simd_float4x4
    /// 指合わせで現実空間の位置を合わせ済みか（`false` ならリモート）
    public var isAligned: Bool

    public init(toShared: simd_float4x4, isAligned: Bool) {
        self.toShared = toShared
        self.isAligned = isAligned
    }

    /// 指合わせしていない状態
    public static let unaligned = SharedSpaceInfo(toShared: matrix_identity_float4x4, isAligned: false)
}

// MARK: - CoordinateTransforms + SharedSpace

@available(visionOS 26.0, *)
extension CoordinateTransforms {
    /// 自端末が指合わせ済み（現地）か
    public var isAligned: Bool { mySharedSpace.isAligned }

    /// 指定した Peer と、現実空間の位置が揃っているか
    ///
    /// 両方が指合わせ済みなら `true` です。どちらかが指合わせしていなければ、互いにリモートとして扱います。
    public func isColocated(with peerId: Int) -> Bool {
        guard isAligned else { return false }
        return affineMatrixs[peerId] != nil || peerSharedSpaces[peerId]?.isAligned == true
    }

    /// 自端末の座標を、指定した Peer の座標に変換する行列
    ///
    /// - 直接指合わせした相手: 指合わせで求めた行列
    /// - それ以外: 共有空間を経由した行列（相手の `toShared` の逆行列 × 自分の `toShared`）
    ///
    /// 相手の共有空間をまだ受け取っていなければ `nil` です。
    /// 位置のやり取りには使わず、共有空間の座標で送ってください（`sharedMatrix(fromDisplay:)`）。
    /// 非推奨の `run(transforming:)` のために、`connect(to:)` すると `RPCModel` にこの関数が設定されます。
    public func affineMatrix(to peerId: Int) -> simd_float4x4? {
        if let direct = affineMatrixs[peerId] { return direct }
        guard let peer = peerSharedSpaces[peerId] else { return nil }
        return peer.toShared.inverse * mySharedSpace.toShared
    }

    // MARK: - 置き場所（この端末の表示だけに関わる）

    /// 共有空間の置き場所を動かせるか（指合わせしていない間だけ `true`）
    public var canMovePlacement: Bool { !isAligned }

    /// 共有空間の置き場所を変える
    ///
    /// 指合わせ済みのときは現実空間に合わせて固定されているので、何もせず `false` を返します。
    @discardableResult
    public func setPlacement(_ placement: simd_float4x4) -> Bool {
        guard canMovePlacement else { return false }
        self.placement = placement
        return true
    }

    /// 置き場所を原点に戻す
    public func resetPlacement() {
        placement = matrix_identity_float4x4
    }

    // MARK: - 表示と入力の境界

    /// 共有空間 → この端末の表示座標（RealityView のコンテンツ座標）の変換
    ///
    /// - 指合わせ済み（現地）: `toShared` の逆行列。共有空間が現実空間に重なる
    /// - リモート: `placement`。共有空間を好きな場所に置ける
    ///
    /// リモートの `toShared` は単位行列、指合わせ済みの `placement` は単位行列なので、どちらも `placement × toShared⁻¹` で表せます。
    /// `SharedSpaceRoot` はこの値をエンティティの位置に反映します。
    public var sharedToDisplay: simd_float4x4 {
        placement * mySharedSpace.toShared.inverse
    }

    /// 共有空間の座標を、この端末で表示する座標に変換する
    ///
    /// `SharedSpaceRoot` を使わずに自分で表示する場合に使います。
    public func displayMatrix(fromShared matrix: simd_float4x4) -> simd_float4x4 {
        sharedToDisplay * matrix
    }

    /// この端末の座標（手の位置などセンサーの値）を、送信用の共有空間の座標に変換する
    ///
    /// ```swift
    /// let hand = coordinateTransforms.sharedMatrix(fromDisplay: handAnchor.originFromAnchorTransform)
    /// rpcModel.run(syncAll: HandEntity.request(.update(.init(matrix: hand))))
    /// ```
    public func sharedMatrix(fromDisplay matrix: simd_float4x4) -> simd_float4x4 {
        sharedToDisplay.inverse * matrix
    }

    /// 共有空間から抜ける（指合わせの結果を捨て、リモートの状態に戻る）
    public func leaveSharedSpace() {
        affineMatrixs.removeAll()
        mySharedSpace = .unaligned
    }

    public struct PublishSharedSpaceParam: Codable, Sendable {
        /// 送信元の Peer ID
        public let peerId: Int
        public let space: SharedSpaceInfo

        public init(peerId: Int, space: SharedSpaceInfo) {
            self.peerId = peerId
            self.space = space
        }
    }

    func publishSharedSpace(param: PublishSharedSpaceParam) -> RPCResult {
        // 他人の共有空間を上書きさせない
        if let failure = rejectSpoofedSender(param.peerId, in: "publishSharedSpace") { return failure }
        peerSharedSpaces[param.peerId] = param.space
        return .success(())
    }

    // MARK: - 指合わせ

    /// 相手を選んだときに、指合わせ開始時点の自分の共有空間を相手へ直接知らせる
    ///
    /// 指合わせの完了時は、両端末がこの値どうしで判断するので、結論が食い違いません。
    /// 組み込みの画面（`SelectingPeerView`）が `initOtherPeer` の直後に呼びます。
    @discardableResult
    public func announceAlignmentSpace(via rpcModel: RPCModel) -> RPCResult {
        guard session.isMyPeerInitialized, session.isOtherPeerInitialized else {
            return .failure(RPCError("announceAlignmentSpace: 指合わせの相手が決まっていません"))
        }
        let space = session.mySharedSpaceAtStart ?? mySharedSpace
        return rpcModel.run(
            remoteOnly: CoordinateTransformEntity.request(
                .announceAlignmentSpace(.init(peerId: session.myPeerId, space: space)), to: session.otherPeerId))
    }

    /// 指合わせの相手から、開始時点の共有空間を受け取る
    func announceAlignmentSpace(param: PublishSharedSpaceParam) -> RPCResult {
        if let failure = rejectSpoofedSender(param.peerId, in: "announceAlignmentSpace") { return failure }
        alignmentSpaces[param.peerId] = param.space
        return .success(())
    }

    /// 指合わせの完了時に、どちらかが相手の共有空間に合わせる
    ///
    /// 両端末が同じ結論を出せるように、どちらも「指合わせ開始時点に互いが知らせ合った値」だけで判断します。
    /// - 片方だけが指合わせ済み: 指合わせしていない方が合わせる（既存のグループに加わる）
    /// - どちらも同じ状態: クライアント（Peer ID が小さい方）がホストに合わせる
    ///
    /// 相手からの通知（`announceAlignmentSpace`）をまだ受け取っていなければ、推測せずに失敗します。
    func joinSharedSpace(toOther: simd_float4x4) -> RPCResult {
        guard let other = alignmentSpaces[session.otherPeerId] else {
            return .failure(RPCError("指合わせの相手の共有空間をまだ受け取っていません。もう一度やり直してください"))
        }
        session.otherSharedSpaceAtStart = other
        let mine = session.mySharedSpaceAtStart ?? mySharedSpace
        let shouldAdopt = mine.isAligned != other.isAligned ? !mine.isAligned : !session.isHost

        if shouldAdopt {
            // 自分の座標 → 相手の座標 → 共有空間
            mySharedSpace = SharedSpaceInfo(toShared: other.toShared * toOther, isAligned: true)
        } else {
            mySharedSpace = SharedSpaceInfo(toShared: mine.toShared, isAligned: true)
        }
        return .success(())
    }

    // MARK: - connect

    /// `RPCModel` とつなぎ、共有空間を他の端末とやり取りできるようにする
    ///
    /// - `rpcModel.affineMatrixProvider` に `affineMatrix(to:)` を設定する
    /// - 自端末の共有空間が変わったとき、新しい端末が接続したときに、全員へ公開する
    ///
    /// `SharedCoordinateImmersiveView` の座標共有 UI を開くと自動で呼ばれます。
    /// 指合わせをしないリモート端末では、アプリの起動時に呼んでください。何度呼んでも構いません。
    ///
    /// - Precondition: `rpcModel` は MainActor 上で作られている必要があります（SwiftUI の View などから作れば満たされます）。
    ///   共有空間の再通知や `SharedSpaceRoot` は MainActor から `CoordinateTransforms` を読むので、
    ///   受信したリクエストを別のアクターで処理すると、同じ値を 2 つのアクターから同時に触ってしまいます。
    @MainActor
    public func connect(to rpcModel: RPCModel) {
        precondition(
            rpcModel.isMainActorIsolated,
            "CoordinateTransforms.connect(to:) には MainActor 上で作った RPCModel を渡してください")
        rpcModel.transformingMatrixProvider = { [weak self] peerId in
            self?.affineMatrix(to: peerId)
        }
        sharedSpaceDidChange = { [weak self, weak rpcModel] _ in
            guard let self, let rpcModel else { return }
            self.publish(to: rpcModel)
        }

        let identifier = ObjectIdentifier(rpcModel)
        if connectedModel != identifier {
            connectedModel = identifier
            knownPeerKeys = Set(rpcModel.peerWrapper.standby.map(\.key))
            rpcModel.peerWrapper.addStandbyObserver { [weak self, weak rpcModel] in
                guard let self, let rpcModel, self.connectedModel == ObjectIdentifier(rpcModel) else { return }
                let current = Set(rpcModel.peerWrapper.standby.map(\.key))
                let hasNewPeer = !current.isSubset(of: self.knownPeerKeys)
                self.knownPeerKeys = current
                // 新しく接続した端末にも自分の共有空間を知らせる
                if hasNewPeer { self.publish(to: rpcModel) }
            }
        }
        startRepublishing(to: rpcModel)
        publish(to: rpcModel)
    }

    /// 取りこぼし対策として、共有空間を一定間隔で公開し直す
    @MainActor
    private func startRepublishing(to rpcModel: RPCModel) {
        republishTask?.cancel()
        guard let interval = sharedSpaceRepublishInterval else { return }
        republishTask = Task { @MainActor [weak self, weak rpcModel] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, let rpcModel else { return }
                self.publish(to: rpcModel)
            }
        }
    }

    private func publish(to rpcModel: RPCModel) {
        guard !rpcModel.peerWrapper.standby.isEmpty else { return }
        let request = CoordinateTransformEntity.request(
            .publishSharedSpace(.init(peerId: rpcModel.peerWrapper.mine.id, space: mySharedSpace)))
        rpcModel.send(request)
    }
}
