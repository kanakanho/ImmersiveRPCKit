//
//  CoordinateTransformModel.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

import Foundation
import Observation
import simd

@available(visionOS 26.0, *)
@Observable
public class CoordinateTransforms {
    public struct CoordinateSession {
        /// 交換元の id
        public var myPeerId: Int
        /// 交換元 id が初期化済みか
        public var isMyPeerInitialized: Bool
        /// 交換先の id
        public var otherPeerId: Int
        /// 交換先 id が初期化済みか
        public var isOtherPeerInitialized: Bool
        /// 座標変換行列のリスト
        public var A: [simd_float4x4]
        /// 座標変換行列のリスト
        public var B: [simd_float4x4]
        /// 座標変換行列の状態
        public var state: PreparationState
        /// 座標の交換を管理するフラグ
        public var requestedTransform: Bool
        ///  座標を交換する回数
        public var matrixCount: Int {
            didSet {
                if matrixCount >= matrixCountLimit {
                    state = .confirm
                }
            }
        }
        ///  座標を交換する回数の上限
        public var matrixCountLimit: Int
        /// A側の座標変換行列からB側の座標変換行列へのアフィン行列
        public var affineMatrixAtoB: simd_float4x4
        /// B側の座標変換行列からA側の座標変換行列へのアフィン行列
        public var affineMatrixBtoA: simd_float4x4
        /// 座標変換の許容誤差 (m)。推定に使った点の残差の RMSE がこれを超えると計算を失敗させる
        public var rmseTolerance: Double
        /// 直近に計算した座標変換の品質
        public var registrationQuality: RegistrationQuality?
        /// 指合わせを始めた時点の自端末の共有空間（どちらが相手の座標系に合わせるかを決めるために使う）
        public var mySharedSpaceAtStart: SharedSpaceInfo?
        /// 指合わせを始めた時点の相手の共有空間
        public var otherSharedSpaceAtStart: SharedSpaceInfo?

        public var isHost: Bool {
            myPeerId > otherPeerId
        }

        public var hostPeerId: Int {
            max(myPeerId, otherPeerId)
        }

        public var clientPeerId: Int {
            min(myPeerId, otherPeerId)
        }

        public enum PreparationState: Codable, Sendable {
            case initial
            case selecting
            case getTransformMatrixHost
            case getTransformMatrixClient
            case confirm
            case prepared
        }

        public init(state: PreparationState = .initial) {
            self.myPeerId = 0
            self.isMyPeerInitialized = false
            self.otherPeerId = 0
            self.isOtherPeerInitialized = false
            self.A = []
            self.B = []
            self.state = state
            self.requestedTransform = false
            self.matrixCount = 0
            self.matrixCountLimit = 6
            self.affineMatrixAtoB = .init()
            self.affineMatrixBtoA = .init()
            self.rmseTolerance = 0.02
            self.registrationQuality = nil
            self.mySharedSpaceAtStart = nil
            self.otherSharedSpaceAtStart = nil
        }

        mutating func appendTransform(peerId: Int, matrix: simd_float4x4) -> RPCResult {
            guard isMyPeerInitialized && isOtherPeerInitialized else {
                return .failure(RPCError("setTransform: peerId が未初期化です"))
            }

            if peerId == hostPeerId {
                A.append(matrix)
                matrixCount = A.count
            } else if peerId == clientPeerId {
                B.append(matrix)
                matrixCount = B.count
            } else {
                return .failure(RPCError("setTransform: 不明な peerId \(peerId)"))
            }

            return .success(())
        }
    }

    public var session: CoordinateSession = .init()
    /// 計算が完了したアフィン行列
    public var affineMatrixs: [Int: simd_float4x4] = [:]

    /// 自端末の共有空間（自端末の座標 → 共有空間の変換と、指合わせ済みかどうか）
    public internal(set) var mySharedSpace: SharedSpaceInfo = .unaligned {
        didSet {
            // 指合わせが済んだら、リモート用の置き場所は使わないので原点に戻す
            if mySharedSpace.isAligned && !oldValue.isAligned { placement = matrix_identity_float4x4 }
            if mySharedSpace != oldValue { sharedSpaceDidChange?(mySharedSpace) }
        }
    }
    /// 共有空間をこの端末のどこに表示するか（共有空間 → 表示の座標 の変換）
    ///
    /// 指合わせしていない間（リモート）だけ `setPlacement(_:)` で動かせます。指合わせ済みなら常に単位行列です。
    /// この端末の表示だけに関わる値で、他の端末には送りません。
    public internal(set) var placement: simd_float4x4 = matrix_identity_float4x4
    /// 他の端末が公開した共有空間（キーは Peer ID）
    public internal(set) var peerSharedSpaces: [Int: SharedSpaceInfo] = [:]
    /// 指合わせの相手が、相手を選んだ時点で知らせてきた共有空間（キーは Peer ID）
    @ObservationIgnored var alignmentSpaces: [Int: SharedSpaceInfo] = [:]
    /// `mySharedSpace` が変わったときに呼ばれる（`connect(to:)` が他端末への公開に使う）
    @ObservationIgnored var sharedSpaceDidChange: ((SharedSpaceInfo) -> Void)?
    /// `connect(to:)` 済みの RPCModel
    @ObservationIgnored var connectedModel: ObjectIdentifier?
    /// 最後に確認した接続中の Peer の key
    @ObservationIgnored var knownPeerKeys: Set<String> = []
    /// 共有空間を定期的に公開し直す間隔（`nil` なら定期的には送らない）
    ///
    /// 通知の取りこぼしがあっても、この間隔で他の端末の情報がそろいます。`connect(to:)` の前に設定してください。
    @ObservationIgnored public var sharedSpaceRepublishInterval: Duration? = .seconds(5)
    /// 定期的に公開し直すタスク
    @ObservationIgnored var republishTask: Task<Void, Never>?

    public init() {}

    deinit {
        republishTask?.cancel()
    }

    // MARK: - 送信元の確認

    /// 引数の Peer ID が、実際の送信元と違えば失敗を返す（自端末での実行なら確認しない）
    func rejectSpoofedSender(_ claimed: Int, in method: String) -> RPCResult? {
        guard let sender = RPCContext.senderPeerId, sender != claimed else { return nil }
        return .failure(RPCError("\(method): peerId \(claimed) が送信元 \(sender) と一致しません"))
    }

    /// 自端末でだけ実行するメソッドが、他の端末から呼ばれたら失敗を返す
    func rejectRemoteCall(_ method: String) -> RPCResult? {
        guard RPCContext.senderPeerId != nil else { return nil }
        return .failure(RPCError("\(method) は他の端末から呼び出せません"))
    }

    /// 指合わせ中の相手以外から呼ばれたら失敗を返す（自端末での実行なら確認しない）
    func rejectNonPartner(_ method: String) -> RPCResult? {
        guard let sender = RPCContext.senderPeerId else { return nil }
        guard session.isOtherPeerInitialized, sender == session.otherPeerId else {
            return .failure(RPCError("\(method): 指合わせ中の相手ではない端末 \(sender) からの呼び出しです"))
        }
        return nil
    }

    public struct InitMyPeerParam: Codable, Sendable {
        /// アクセス元の peerIdHash
        public let peerId: Int
        public init(peerId: Int) { self.peerId = peerId }
    }
    ///  初期化
    ///  座標交換の工程の1つ目
    /// - Parameter param: `InitPeerParam`
    /// - Returns: `RPCResult`
    func initMyPeer(param: InitMyPeerParam) -> RPCResult {
        if let failure = rejectRemoteCall("initMyPeer") { return failure }
        // 新しく設定を始める CoordinateTransformEntity を定義
        session = CoordinateSession(state: .initial)
        session.myPeerId = param.peerId
        session.isMyPeerInitialized = true
        return .success(())
    }

    public struct InitOtherPeerParam: Codable, Sendable {
        /// アクセス先の peerIdHash
        public let peerId: Int
        public init(peerId: Int) { self.peerId = peerId }
    }

    /// 相手の PeerId を登録
    /// 座標交換の工程の2つ目
    /// - Parameter param: `InitOtherPeerParam`
    /// - Returns: `RPCResult`
    func initOtherPeer(param: InitOtherPeerParam) -> RPCResult {
        if let failure = rejectRemoteCall("initOtherPeer") { return failure }
        session.otherPeerId = param.peerId
        session.isOtherPeerInitialized = true
        // 指合わせの途中で相手の公開内容が変わっても、両端末が同じ判断をできるように開始時点の状態を残す
        session.mySharedSpaceAtStart = mySharedSpace
        session.otherSharedSpaceAtStart = nil
        return .success(())
    }

    ///  初期化
    ///  - Parameter param: `ResetPeerParam`
    ///  - Returns: `RPCResult`
    func resetPeer() -> RPCResult {
        if let failure = rejectRemoteCall("resetPeer") { return failure }
        // 初期化
        session = CoordinateSession(state: .initial)
        return .success(())
    }

    /// 座標変換行列の取得を要求
    /// - Parameter param: `RequestTransform`
    /// - Returns: `RPCResult`
    func requestTransform() -> RPCResult {
        if let failure = rejectNonPartner("requestTransform") { return failure }
        guard session.state == .getTransformMatrixHost || session.state == .getTransformMatrixClient
        else {
            return .failure(RPCError("requestTransform: 不正な状態 \(session.state) で呼び出されました"))
        }
        print("座標変換行列の取得を要求")
        session.requestedTransform = true
        return .success(())
    }

    public struct SetTransformParam: Codable, Sendable {
        /// リクエスト元の peerIdHash
        public let peerId: Int
        public let matrix: simd_float4x4
    }

    func setTransform(param: SetTransformParam) -> RPCResult {
        if let failure = rejectSpoofedSender(param.peerId, in: "setTransform") { return failure }
        if let failure = rejectNonPartner("setTransform") { return failure }
        print("座標変換行列を受け取りました: peerId=\(param.peerId), matrix=\(param.matrix))")

        let appendResult = session.appendTransform(peerId: param.peerId, matrix: param.matrix)
        if case .failure = appendResult {
            return appendResult
        }
        session.requestedTransform = false

        return .success(())
    }

    public struct SetStateParam: Codable, Sendable {
        public let state: CoordinateSession.PreparationState
        public init(state: CoordinateSession.PreparationState) { self.state = state }
    }

    ///  座標変換行列の状態を変更
    ///  - Parameter param: `SetStateParam`
    ///  - Returns: `RPCResult`
    func setState(param: SetStateParam) -> RPCResult {
        if let failure = rejectRemoteCall("setState") { return failure }
        session.state = param.state
        return .success(())
    }

    ///  指先の位置から、A 座標を B 座標へ写す剛体変換を推定する（Umeyama 法）
    ///
    ///  RMSE が許容値を超えるとき、点数に余裕があれば外れ値を 1 点除いて再推定する。
    ///  - Returns: 推定結果。A と B の個数が揃っていない、3 点未満、または点が一直線上のときは `nil`
    func evaluateRegistration() -> (matrix: simd_float4x4, quality: RegistrationQuality)? {
        let A = session.A.map { SIMD3<Double>($0.position) }
        let B = session.B.map { SIMD3<Double>($0.position) }
        guard A.count == B.count,
            let estimate = calcRobustRigidTransform(from: A, to: B, rmseTolerance: session.rmseTolerance)
        else { return nil }
        let m = estimate.matrix
        let matrix = simd_float4x4(
            columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1), SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3)))
        return (matrix, estimate.quality)
    }

    ///  座標変換行列を計算
    ///  - Returns: `RPCResult`。残差が `rmseTolerance` を超える場合は失敗
    func clacAffineMatrix() -> RPCResult {
        if let failure = rejectRemoteCall("clacAffineMatrix") { return failure }
        guard session.state == .confirm else {
            return .failure(
                RPCError("clacAffineMatrix: confirm 状態でないため計算できません (current: \(session.state))"))
        }

        // それぞれの要素が matrixCount 個存在しなければエラーを返す
        if session.A.count != session.matrixCount || session.B.count != session.matrixCount {
            return .failure(RPCError("座標変換行列は\(session.matrixCount)つ必要です"))
        }

        guard let (matrix, quality) = evaluateRegistration() else {
            return .failure(RPCError("clacAffineMatrix: 座標変換を計算できません。指先の位置が一直線上に並んでいないか確認してください"))
        }
        session.registrationQuality = quality

        guard quality.rmse <= session.rmseTolerance else {
            return .failure(
                RPCError(
                    "座標のずれが大きすぎます (RMSE \(Self.millimeters(quality.rmse)) mm > 許容 \(Self.millimeters(session.rmseTolerance)) mm)。もう一度計測してください"
                ))
        }

        session.affineMatrixAtoB = matrix
        session.affineMatrixBtoA = matrix.inverse
        return .success(())
    }

    private static func millimeters(_ meters: Double) -> String {
        String(format: "%.1f", meters * 1000)
    }

    func getAffineMatrixAtoB(peerId: Int) -> (simd_float4x4, Bool) {
        if session.affineMatrixAtoB == .init() {
            return (.init(), false)
        }
        return (session.affineMatrixAtoB, true)
    }

    func setAffineMatrix() -> RPCResult {
        if let failure = rejectRemoteCall("setAffineMatrix") { return failure }
        let toOther = session.isHost ? session.affineMatrixAtoB : session.affineMatrixBtoA
        if case .failure(let error) = joinSharedSpace(toOther: toOther) {
            return .failure(error)
        }
        affineMatrixs[session.otherPeerId] = toOther
        return .success(())
    }

    func getNextIndexFingerTipPosition() -> SIMD3<Float>? {
        guard session.isHost else {
            print("is not a host")
            return nil
        }

        var basePosition: SIMD3<Float>?

        if session.myPeerId == session.hostPeerId {
            basePosition = session.A.first?.position
        } else if session.myPeerId == session.clientPeerId {
            basePosition = session.B.first?.position
        }

        guard let position = basePosition else {
            print("basePosition is nil")
            return nil
        }

        let offsetIndex = session.matrixCount - 1
        let offset = Self.guideOffsets.indices.contains(offsetIndex) ? Self.guideOffsets[offsetIndex] : .zero

        return position + offset
    }

    /// 1 点目の位置を基準にした、2 点目以降の指先の目安位置。
    /// 回転の誤差は点の広がりが大きいほど小さくなるため、立方体の頂点に近い非共面の配置にしている。
    static let guideOffsets: [SIMD3<Float>] = {
        let d: Float = 0.3
        return [
            SIMD3<Float>(0, d, 0),
            SIMD3<Float>(d, 0, 0),
            SIMD3<Float>(0, 0, d),
            SIMD3<Float>(d, d, 0),
            SIMD3<Float>(0, d, d),
        ]
    }()
}

///  座標変換処理を行う構造体
@available(visionOS 26.0, *)
public struct CoordinateTransformEntity: RPCEntity {
    /// JSON での識別キー
    public static let codingKey = "coordinateTransformEntity"

    // MARK: - BroadcastMethod（全 Peer へ送信）

    public enum BroadcastMethod: RPCBroadcastMethod {
        public typealias Handler = CoordinateTransforms

        /// 自端末の共有空間を他の端末に知らせる
        case publishSharedSpace(CoordinateTransforms.PublishSharedSpaceParam)

        public func execute(on handler: Handler) -> RPCResult {
            switch self {
            case .publishSharedSpace(let p):
                return handler.publishSharedSpace(param: p)
            }
        }

        public enum CodingKeys: CodingKey {
            case publishSharedSpace
        }
    }

    // MARK: - UnicastMethod（特定 Peer へ送信）

    public enum UnicastMethod: RPCUnicastMethod {
        public typealias Handler = CoordinateTransforms

        case initMyPeer(CoordinateTransforms.InitMyPeerParam)
        case initOtherPeer(CoordinateTransforms.InitOtherPeerParam)
        case setTransform(CoordinateTransforms.SetTransformParam)
        case requestTransform
        case clacAffineMatrix
        case setState(CoordinateTransforms.SetStateParam)
        case setAffineMatrix
        case resetPeer
        /// 指合わせの開始時点の共有空間を相手に知らせる
        case announceAlignmentSpace(CoordinateTransforms.PublishSharedSpaceParam)

        // MARK: execute
        public func execute(on handler: Handler) -> RPCResult {
            switch self {
            case .initMyPeer(let p):
                return handler.initMyPeer(param: p)
            case .initOtherPeer(let p):
                return handler.initOtherPeer(param: p)
            case .setTransform(let p):
                return handler.setTransform(param: p)
            case .requestTransform:
                return handler.requestTransform()
            case .clacAffineMatrix:
                return handler.clacAffineMatrix()
            case .setState(let p):
                return handler.setState(param: p)
            case .setAffineMatrix:
                return handler.setAffineMatrix()
            case .resetPeer:
                return handler.resetPeer()
            case .announceAlignmentSpace(let p):
                return handler.announceAlignmentSpace(param: p)
            }
        }

        // MARK: Codable
        public enum CodingKeys: CodingKey {
            case initMyPeer
            case initOtherPeer
            case setTransform
            case requestTransform
            case clacAffineMatrix
            case setState
            case setAffineMatrix
            case resetPeer
            case announceAlignmentSpace
        }
    }
}
