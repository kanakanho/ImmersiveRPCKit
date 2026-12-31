//
//  RPCModel.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

import Foundation
import OSLog
import Observation
import simd

// MARK: - RequestSchema

/// 内部ワイヤーフォーマット
///
/// ユーザーは `RPCRequest` を介して `RPCModel.send(_:)` を使います。
/// `RequestSchema` は `RPCModel` 内部でのみ使用されます。
struct RequestSchema: Encodable {
    /// 通信の一意な ID
    let id: UUID
    /// 通信元の Peer の一意な ID
    let peerId: Int
    /// RPC のメソッド（型消去済み）
    let method: AnyRPCMethod

    init(id: UUID = UUID(), peerId: Int, method: AnyRPCMethod) {
        self.id = id
        self.peerId = peerId
        self.method = method
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(peerId, forKey: .peerId)
        var methodContainer = container.nestedContainer(
            keyedBy: DynamicCodingKey.self,
            forKey: .method
        )
        let entityKey = DynamicCodingKey(stringValue: method.entityCodingKey)!
        let methodEncoder = methodContainer.superEncoder(forKey: entityKey)
        try method.encode(to: methodEncoder)
    }

    private enum CodingKeys: String, CodingKey {
        case id, peerId, method
    }
}

extension RequestSchema: Decodable {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.peerId = try container.decode(Int.self, forKey: .peerId)
        let methodContainer = try container.nestedContainer(
            keyedBy: DynamicCodingKey.self, forKey: .method)
        guard let entityKey = methodContainer.allKeys.first else {
            throw DecodingError.dataCorruptedError(
                forKey: CodingKeys.method, in: container,
                debugDescription: "method field is empty"
            )
        }
        let methodDecoder = try methodContainer.superDecoder(forKey: entityKey)
        guard let registry = decoder.userInfo[.methodRegistry] as? MethodRegistry else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "MethodRegistry が未設定です。decoder.userInfo[.methodRegistry] に per-instance MethodRegistry を設定してください。"
                )
            )
        }
        self.method = try registry.decode(
            entityKey: entityKey.stringValue,
            from: methodDecoder
        )
    }
}

// MARK: - RPCModel

/// RPC を管理するクラス
///
/// ## 新しい Entity を追加するには
/// 1. `RPCEntity` に準拠した struct と `BroadcastMethod` / `UnicastMethod` を実装する
/// 2. ハンドラオブジェクトを生成し、`RPCEntityRegistration<E>(handler:)` でエントリを作る
/// 3. `RPCModel.init(entities:)` の `entities` 引数に渡す
///
/// `RPCModel` 自体は一切変更不要です。
///
/// ```swift
/// let coordinateTransforms = CoordinateTransforms()
///
/// let rpcModel = RPCModel(
///     sendExchangeDataWrapper: send,
///     receiveExchangeDataWrapper: receive,
///     peerWrapper: peerWrapper,
///     entities: [
///         RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms)
///     ]
/// )
/// ```
/// - Note: `RPCModel` は特定のアクターに束縛されません。
///   受信したリクエストのハンドラは、`RPCModel` を生成したアクター（SwiftUI から生成した場合は MainActor）上で実行されます。
///   ローカル実行・送信を行う `run` 系メソッドも同じアクターから呼び出してください。
@available(visionOS 26.0, *)
@Observable
public class RPCModel {
    /// 送信するデータ
    private var sendExchangeDataWrapper = ExchangeDataWrapper()
    /// 受信したデータ
    private var receiveExchangeDataWrapper = ExchangeDataWrapper()

    /// この RPCModel 専用のレジストリインスタンス。
    let methodRegistry = MethodRegistry()

    public var peerWrapper = RPCPeerWrapper()

    @available(*, deprecated, renamed: "peerWrapper")
    public var mcPeerIDUUIDWrapper: RPCPeerWrapper {
        get { peerWrapper }
        set { peerWrapper = newValue }
    }

    /// `run(transforming:_:)` で使用するアフィン行列のプロバイダ
    ///
    /// Peer ID を受け取り対応するアフィン行列を返します。
    /// `nil` を返した Peer はスキップされます。
    /// ```swift
    /// rpcModel.affineMatrixProvider = { peerId in
    ///     coordinateTransforms.affineMatrixs[peerId]
    /// }
    /// ```
    @available(*, deprecated, message: "座標は共有空間で送ってください。CoordinateTransforms.sharedMatrix(fromDisplay:) と SharedSpaceRoot を使います")
    public var affineMatrixProvider: ((Int) -> simd_float4x4?)? {
        get { transformingMatrixProvider }
        set { transformingMatrixProvider = newValue }
    }
    /// `affineMatrixProvider` の中身（ライブラリ内から非推奨の警告なしに設定するため）
    @ObservationIgnored var transformingMatrixProvider: ((Int) -> simd_float4x4?)?

    private let jsonDecoder = JSONDecoder()
    private let jsonEncoder = JSONEncoder()

    /// 受信ストリームの購読タスク
    @ObservationIgnored
    private var receiveStreamTask: Task<Void, Never>?

    /// 受信したリクエストを処理するアクター（`init` の `isolation`）
    @ObservationIgnored
    let isolation: (any Actor)?

    /// MainActor 上で受信したリクエストを処理するか
    var isMainActorIsolated: Bool {
        guard let isolation else { return false }
        return isolation === MainActor.shared
    }

    /// - Parameters:
    ///   - sendExchangeDataWrapper: 送信用ラッパー
    ///   - receiveExchangeDataWrapper: 受信用ラッパー
    ///   - peerWrapper: Peer 管理ラッパー
    ///   - entities: 利用する Entity の登録エントリ（`RPCEntityRegistration<E>(handler:)` で生成）
    ///   - isolation: 受信したリクエストを処理するアクター。省略時は呼び出し元のアクター
    public init(
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        peerWrapper: RPCPeerWrapper,
        entities: [any RPCEntityRegistrable] = [],
        isolation: isolated (any Actor)? = #isolation
    ) {
        self.sendExchangeDataWrapper = sendExchangeDataWrapper
        self.receiveExchangeDataWrapper = receiveExchangeDataWrapper
        self.peerWrapper = peerWrapper
        self.isolation = isolation

        jsonDecoder.userInfo[.methodRegistry] = methodRegistry

        // ユーザー定義 Entity を登録
        for entry in entities {
            entry._register(into: methodRegistry)
        }

        // フレームワーク内部用 Entity（変更不要）
        // Error: 受信時にログ出力する（デフォルト動作）
        methodRegistry.register(
            ErrorEntitiy.self,
            handler: ErrorHandler { message in
                print("[ImmersiveRPCKit] Remote error: \(message)")
            }
        )

        // AsyncStream を直接購読→メッセージの欠落を防ぐ
        // Task を保持することで RPCModel の deinit 時に確実にキャンセルできる
        // isolation をキャプチャし、受信処理を生成元と同じアクター上で行う
        let stream = receiveExchangeDataWrapper.stream
        receiveStreamTask = Task { [weak self] in
            _ = isolation
            for await value in stream {
                guard !Task.isCancelled, let self else { break }
                self.receiveExchangeDataDidChange(value)
            }
        }
    }

    @available(*, deprecated, renamed: "init(sendExchangeDataWrapper:receiveExchangeDataWrapper:peerWrapper:entities:isolation:)")
    public convenience init(
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        mcPeerIDUUIDWrapper: RPCPeerWrapper,
        entities: [any RPCEntityRegistrable] = [],
        isolation: isolated (any Actor)? = #isolation
    ) {
        self.init(
            sendExchangeDataWrapper: sendExchangeDataWrapper,
            receiveExchangeDataWrapper: receiveExchangeDataWrapper,
            peerWrapper: mcPeerIDUUIDWrapper,
            entities: entities,
            isolation: isolation
        )
    }

    deinit {
        receiveStreamTask?.cancel()
    }

    func receiveExchangeDataDidChange(_ exchangeData: ExchangeData) {
        guard let request = try? jsonDecoder.decode(RequestSchema.self, from: exchangeData.data) else {
            print("[ImmersiveRPCKit] Failed to decode request")
            return
        }
        // トランスポートが送信元を確認できた場合、名乗った Peer ID と違うものは捨てる（なりすまし対策）
        // 送信元を確認できないトランスポート（peerId == 0）では、名乗った値をそのまま使う
        let verifiedSender = exchangeData.peerId
        if verifiedSender != 0, request.peerId != verifiedSender {
            print("[ImmersiveRPCKit] Dropped a request: peerId \(request.peerId) does not match the sender \(verifiedSender)")
            return
        }
        _ = receiveRequest(request)
    }

    // MARK: - run

    // - BroadcastRequest（全員へ broadcast）
    //   - run(syncAll:)       — ローカル実行 + broadcast 送信
    // - UnicastRequest（特定 Peer へ unicast）
    //   - run(localOnly:)     — ローカルのみ実行、送信なし
    //   - run(remoteOnly:)    — request.targetPeerId へ unicast 送信のみ
    //   - run(remoteOnly:toEach:) — 複数 Peer へそれぞれ unicast 送信
    //   - run(sync:)       — ローカル実行 + request.targetPeerId へ unicast 送信
    //   - run(syncAll:toEach:)— ローカル実行 + 複数 Peer へ unicast 送信
    //   - run(transforming:)  — 非推奨。座標は共有空間で送り run(syncAll:) を使う

    // MARK: BroadcastRequest

    /// BroadcastMethod をローカルで実行し、成功したら全 Peer へ送信する
    ///
    /// ローカル実行が失敗した場合はネットワーク送信をスキップします。
    ///
    /// ```swift
    /// rpcModel.run(syncAll: ChatEntity.request(.sendMessage(.init(text: "hello"))))
    /// ```
    @discardableResult
    public func run(syncAll request: RPCBroadcastRequest) -> RPCResult {
        let localResult = executeLocally(request.method)
        if case .failure = localResult {
            return localResult
        }
        logRequest(request)
        return send(request)
    }

    // MARK: UnicastRequest

    /// UnicastMethod をローカルのハンドラだけ実行する（ネットワーク送信なし）
    ///
    /// `to:` は不要です。`Entity.localRequest(_:)` でリクエストを生成してください。
    ///
    /// ```swift
    /// rpcModel.run(localOnly: ChatEntity.localRequest(.directMessage(.init(text: "hi", fromPeerId: myId))))
    /// ```
    @discardableResult
    public func run(localOnly request: RPCLocalRequest) -> RPCResult {
        logRequest(request)
        return executeLocally(request.method)
    }

    /// UnicastMethod を自端末では実行せず、`request.targetPeerId` へのみ送信する
    ///
    /// ```swift
    /// rpcModel.run(remoteOnly: ChatEntity.request(.directMessage(.init(text: "hi")), to: peerId))
    /// ```
    @discardableResult
    public func run(remoteOnly request: RPCUnicastRequest) -> RPCResult {
        logRequest(request)
        return send(request)
    }

    /// UnicastMethod を自端末では実行せず、複数 Peer へそれぞれ送信する
    ///
    /// ```swift
    /// rpcModel.run(
    ///     remoteOnly: ChatEntity.request(.directMessage(.init(text: "hi")), to: 0),
    ///     toEach: .peers([peer1, peer2])
    /// )
    /// ```
    @discardableResult
    public func run(remoteOnly request: RPCUnicastRequest, toEach target: RPCUnicastMultiTarget)
        -> [RPCResult]
    {
        resolvedPeerIds(for: target).map { peerId in
            let request = request.sending(to: peerId)
            logRequest(request)
            return send(request)
        }
    }

    /// UnicastMethod を自端末でも実行し、成功したら `request.targetPeerId` へ送信する
    ///
    /// ローカル実行が失敗した場合はネットワーク送信をスキップします。
    ///
    /// ```swift
    /// rpcModel.run(sync: ChatEntity.request(.directMessage(.init(text: "hi")), to: peerId))
    /// ```
    @discardableResult
    public func run(sync request: RPCUnicastRequest) -> RPCResult {
        let localResult = executeLocally(request.method)
        if case .failure = localResult {
            return localResult
        }
        logRequest(request)
        return send(request)
    }

    /// UnicastMethod を自端末でも実行し、成功したら複数 Peer へそれぞれ送信する
    ///
    /// ローカル実行が失敗した場合はネットワーク送信をスキップします。
    ///
    /// ```swift
    /// rpcModel.run(
    ///     syncAll: ChatEntity.request(.directMessage(.init(text: "hi")), to: 0),
    ///     toEach: .all
    /// )
    /// ```
    @discardableResult
    public func run(syncAll request: RPCUnicastRequest, toEach target: RPCUnicastMultiTarget) -> [RPCResult] {
        let localResult = executeLocally(request.method)
        if case .failure = localResult {
            return [localResult]
        }
        return resolvedPeerIds(for: target).map { peerId in
            let request = request.sending(to: peerId)
            logRequest(request)
            return send(request)
        }
    }

    // MARK: transforming

    /// 各 Peer に合わせて手動で変換した UnicastRequest を送信する（クロージャ版）
    ///
    /// 自端末（`mine.id`）はローカル実行のみ行われ、送信はされません。
    /// `nil` を返した Peer はスキップされます。
    ///
    /// ```swift
    /// rpcModel.run(transforming: .all) { peerId in
    ///     guard let affine = coordinateTransforms.affineMatrix(for: peerId) else { return nil }
    ///     return CoordinateTransformEntity.request(
    ///         .setTransform(.init(peerId: myPeerId, matrix: affine * localMatrix)),
    ///         to: peerId
    ///     )
    /// }
    /// ```
    @available(*, deprecated, message: "座標は共有空間で送り、run(syncAll:) で broadcast してください。CoordinateTransforms.sharedMatrix(fromDisplay:) で変換し、受け取った側は SharedSpaceRoot の子に置きます")
    @discardableResult
    public func run(
        transforming target: RPCUnicastMultiTarget = .all,
        requestFor: (Int) -> RPCUnicastRequest?
    ) -> [RPCResult] {
        let myHash = peerWrapper.mine.id
        if let localRequest = requestFor(myHash) {
            let localResult = executeLocally(localRequest.method)
            if case .failure = localResult {
                return [localResult]
            }
        }
        return resolvedPeerIds(for: target).compactMap { peerId -> RPCResult? in
            guard let request = requestFor(peerId) else { return nil }
            logRequest(request)
            return send(request)
        }
    }

    /// アフィン行列を自動適用して各 Peer に unicast 送信する（プロバイダ指定版）
    ///
    /// `E.UnicastMethod` が `RPCTransformableUnicastMethod` に準拠している必要があります。
    /// 自端末は変換なしでローカル実行のみ。`affineMatrixFor` が `nil` を返した Peer はスキップされます。
    ///
    /// ```swift
    /// rpcModel.run(transforming: .all, ObjectEntity.self, .move(.init(matrix: m))) { peerId in
    ///     coordinateTransforms.affineMatrix(for: peerId)
    /// }
    /// ```
    @available(*, deprecated, message: "座標は共有空間で送り、run(syncAll:) で broadcast してください。CoordinateTransforms.sharedMatrix(fromDisplay:) で変換し、受け取った側は SharedSpaceRoot の子に置きます")
    @discardableResult
    public func run<E: RPCEntity>(
        transforming target: RPCUnicastMultiTarget = .all,
        _ entityType: E.Type,
        _ method: E.UnicastMethod,
        delivery: RPCDelivery = .reliable,
        affineMatrixFor: (Int) -> simd_float4x4?
    ) -> [RPCResult] where E.UnicastMethod: RPCTransformableUnicastMethod {
        let localResult = executeLocally(AnyRPCMethod(entityKey: E.codingKey, unicastMethod: method))
        if case .failure = localResult {
            return [localResult]
        }
        return resolvedPeerIds(for: target).compactMap { peerId -> RPCResult in
            guard let affine = affineMatrixFor(peerId) else {
                return .failure(RPCError("Peer \(peerId) のアフィン行列が取得できませんでした。"))
            }
            let request = E.request(method.applying(affineMatrix: affine), to: peerId).delivery(delivery)
            logRequest(request)
            return send(request)
        }
    }

    /// アフィン行列を自動適用して各 Peer に unicast 送信する（`affineMatrixProvider` 使用版）
    ///
    /// 事前に `rpcModel.affineMatrixProvider` をセットしておく必要があります。
    /// 未設定の場合はエラーの `RPCResult` を返します。
    ///
    /// ```swift
    /// rpcModel.affineMatrixProvider = { peerId in coordinateTransforms.affineMatrix(for: peerId) }
    /// rpcModel.run(transforming: .all, ObjectEntity.self, .move(.init(matrix: m)))
    /// ```
    @available(*, deprecated, message: "座標は共有空間で送り、run(syncAll:) で broadcast してください。CoordinateTransforms.sharedMatrix(fromDisplay:) で変換し、受け取った側は SharedSpaceRoot の子に置きます")
    @discardableResult
    public func run<E: RPCEntity>(
        transforming target: RPCUnicastMultiTarget = .all,
        _ entityType: E.Type,
        _ method: E.UnicastMethod,
        delivery: RPCDelivery = .reliable
    ) -> [RPCResult] where E.UnicastMethod: RPCTransformableUnicastMethod {
        guard let provider = transformingMatrixProvider else {
            return [.failure(RPCError("affineMatrixProvider が未設定です。rpcModel.affineMatrixProvider を先にセットしてください。"))]
        }
        return run(transforming: target, entityType, method, delivery: delivery, affineMatrixFor: provider)
    }

    // MARK: - run private helpers

    /// 自端末でメソッドを実行する
    ///
    /// 受信したリクエストのハンドラの中から呼ばれた場合でも、送信元（`RPCContext.senderPeerId`）は引き継がない。
    private func executeLocally(_ method: AnyRPCMethod) -> RPCResult {
        RPCContext.$senderPeerId.withValue(nil) {
            methodRegistry.execute(method)
        }
    }

    private func resolvedPeerIds(for target: RPCUnicastMultiTarget) -> [Int] {
        switch target {
        case .all:
            return peerWrapper.standby.map(\.id)
        case .peer(let id):
            return [id]
        case .peers(let ids):
            return ids
        }
    }

    // MARK: - send

    /// BroadcastMethod リクエストを全 Peer へブロードキャスト送信する（ローカル実行なし）
    @discardableResult
    func send(_ request: RPCBroadcastRequest) -> RPCResult {
        let schema = RequestSchema(
            peerId: peerWrapper.mine.id,
            method: request.method
        )
        guard let requestData = try? jsonEncoder.encode(schema) else {
            return .failure(RPCError("Failed to encode request"))
        }
        sendExchangeDataWrapper.setData(requestData, delivery: request.delivery)
        return .success(())
    }

    /// UnicastMethod リクエストを指定 Peer へ送信する（ローカル実行なし）
    @discardableResult
    func send(_ request: RPCUnicastRequest) -> RPCResult {
        let schema = RequestSchema(
            peerId: peerWrapper.mine.id,
            method: request.method
        )
        guard let requestData = try? jsonEncoder.encode(schema) else {
            return .failure(RPCError("Failed to encode request"))
        }
        sendExchangeDataWrapper.setData(requestData, to: request.targetPeerId, delivery: request.delivery)
        return .success(())
    }

    // MARK: - receiveRequest

    /// 受信した RPC の実行
    /// - Parameters: request: `RequestSchema`
    /// - Returns: `RPCResult`
    func receiveRequest(_ request: RequestSchema) -> RPCResult {
        let rpcResult = RPCContext.$senderPeerId.withValue(request.peerId) {
            methodRegistry.execute(request.method)
        }

        // 内部 Entity（Error）はここで終了（エラーの返送はしない）
        if request.method.entityCodingKey == ErrorEntitiy.codingKey {
            return rpcResult
        }

        if case .failure(let e) = rpcResult {
            return error(message: e.message, to: request.peerId)
        }

        logRequest(request)
        return rpcResult
    }

    // MARK: - Helpers

    /// エラーを特定 Peer へ送信（内部ヘルパー）
    @discardableResult
    func error(message: String, to peerId: Int) -> RPCResult {
        let method = AnyRPCMethod(
            entityKey: ErrorEntitiy.codingKey,
            unicastMethod: ErrorEntitiy.UnicastMethod.error(.init(errorMessage: message))
        )
        let schema = RequestSchema(peerId: peerWrapper.mine.id, method: method)
        guard let requestData = try? jsonEncoder.encode(schema) else {
            return .failure(RPCError("\"\(message)\" の送信エンコードに失敗しました"))
        }
        sendExchangeDataWrapper.setData(requestData, to: peerId)
        logRequest(schema)
        return .failure(RPCError(message))
    }

    /// RPCMethod の Logger
    private let logger = Logger(subsystem: "com.github.kanakanho.ImmersiveRPCKit", category: "RPC")
    public var isLogging: Bool = false

    private func logRequest(_ schema: RequestSchema) {
        guard isLogging else { return }
        let methodInfo = "\(schema.method.entityCodingKey)"

        logger.debug("[recieved]\t \(methodInfo)")
    }

    private func logRequest(_ request: RPCBroadcastRequest) {
        guard isLogging else { return }
        let methodInfo = "\(request.entityCodingKey)"

        logger.debug("[broadcast]\t \(methodInfo)")
    }

    private func logRequest(_ request: RPCLocalRequest) {
        guard isLogging else { return }
        let methodInfo = "\(request.entityCodingKey)"

        logger.debug("[local]\t \(methodInfo)")
    }

    private func logRequest(_ request: RPCUnicastRequest) {
        guard isLogging else { return }
        let methodInfo = "\(request.entityCodingKey)"

        logger.debug("[unicast]\t [to:\(request.targetPeerId)]\t \(methodInfo)")
    }
}
