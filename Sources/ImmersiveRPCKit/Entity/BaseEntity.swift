//
//  BaseEntity.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

import Foundation
import simd

// MARK: - RPCBroadcastMethod

/// ブロードキャスト（全 Peer 送信）用 RPC メソッドプロトコル
///
/// `RPCRequest(_:)` に渡すと送信先指定なしで全 Peer へ送られます。
/// 片方のスコープのみ持つ Entity では `typealias BroadcastMethod = Never` とします。
/// `Sendable` は `AnyRPCMethod` の `@Sendable` クロージャキャプチャのために必要です。
public protocol RPCBroadcastMethod: Codable, Sendable {
    /// このメソッドを実行するハンドラの型
    associatedtype Handler
    /// ハンドラでメソッドを実行し、結果を返す
    func execute(on handler: Handler) -> RPCResult
}

// MARK: - RPCUnicastMethod

/// ユニキャスト（特定 Peer 送信）用 RPC メソッドプロトコル
///
/// `RPCRequest(_:to:)` に渡すと指定した Peer ID へのみ送られます。
/// 片方のスコープのみ持つ Entity では `typealias UnicastMethod = Never` とします。
/// `Sendable` は `AnyRPCMethod` の `@Sendable` クロージャキャプチャのために必要です。
public protocol RPCUnicastMethod: Codable, Sendable {
    /// このメソッドを実行するハンドラの型
    associatedtype Handler
    /// ハンドラでメソッドを実行し、結果を返す
    func execute(on handler: Handler) -> RPCResult
}

// MARK: - NoMethod placeholder

/// ブロードキャストまたはユニキャストが不要な Entity で使うプレースホルダ型
///
/// ケースなしの uninhabited enum なので、インスタンスを生成できません。
/// `typealias BroadcastMethod = NoMethod<MyHandler>` のようにして使います。
/// `@unchecked Sendable`: ケースがなくインスタンス不存在のため送信されることはなく安全。
public enum NoMethod<H>: RPCBroadcastMethod, RPCUnicastMethod {
    public typealias Handler = H

    public init(from decoder: Decoder) throws {
        throw DecodingError.dataCorrupted(
            .init(
                codingPath: decoder.codingPath,
                debugDescription: "NoMethod cannot be instantiated"
            )
        )
    }

    public func encode(to encoder: Encoder) throws { /* uninhabited */  }

    public func execute(on handler: H) -> RPCResult {
        // 到達不能コード: NoMethod はインスタンス化できないため呼ばれることはない
        .failure(RPCError("NoMethod should never be executed."))
    }
}

// NoMethod はケースなし（uninhabited）のため @unchecked Sendable は安全
extension NoMethod: @unchecked Sendable {}

// MARK: - RPCEntity

/// RPC で利用する Entity の基底プロトコル
///
/// 新しい Entity を追加する手順:
/// 1. `RPCEntity` に準拠した struct を定義し、`static var codingKey` を設定する
/// 2. `BroadcastMethod` / `UnicastMethod` の enum を実装する
///    （片方のみなら `typealias BroadcastMethod = Never` などとする）
/// 3. `RPCEntityRegistration<E>(handler:)` で登録エントリを作り `RPCModel.init(entities:)` に渡す
public protocol RPCEntity {
    /// 全 Peer へブロードキャストするメソッド群（不要なら `NoMethod<HandlerType>`）
    associatedtype BroadcastMethod: RPCBroadcastMethod
    /// 特定 Peer へユニキャストするメソッド群（不要なら `NoMethod<HandlerType>`）
    associatedtype UnicastMethod: RPCUnicastMethod
    /// JSON での識別キー（全 Entity で一意にする）
    static var codingKey: String { get }
}

// MARK: - RPCEntityRegistrable

/// 型パラメータを消去した登録エントリのプロトコル
///
/// - Important: 外部から直接準拠しないでください。`RPCEntityRegistration<E>` を使用してください。
///   `_register(into:)` の引数 `MethodRegistry` は外部からインスタンス化できません。
public protocol RPCEntityRegistrable {
    /// - Note: このメソッドはライブラリ内部でのみ呼び出されます。
    func _register(into registry: MethodRegistry)
}

// MARK: - RPCEntityRegistration

/// Entity 用の登録エントリ
///
/// BroadcastMethod と UnicastMethod で同一ハンドラを共有する Entity に使います。
/// どちらかが不要な場合は `typealias BroadcastMethod = NoMethod<MyHandler>` のように
/// `NoMethod<H>` を使うと、ハンドラ型を揃えつつインスタンス生成を禁止できます。
///
/// ```swift
/// let coordinateTransforms = CoordinateTransforms()
/// let entry = RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms)
/// ```
public struct RPCEntityRegistration<E: RPCEntity>: RPCEntityRegistrable
where E.BroadcastMethod.Handler == E.UnicastMethod.Handler {
    private let _registerImpl: (MethodRegistry) -> Void

    public func _register(into registry: MethodRegistry) {
        _registerImpl(registry)
    }

    public init(_ entityType: E.Type = E.self, handler: E.BroadcastMethod.Handler) {
        _registerImpl = { registry in
            registry.register(E.self, handler: handler)
        }
    }
}

// MARK: - RPCBroadcastRequest

/// BroadcastMethod リクエスト（送信先なし・常にブロードキャスト）
///
/// 直接生成せず、`RPCEntity.request(_:)` を使ってください。
/// このリクエストは `run(remoteOnly:)` / `run(syncAll:)` にのみ渡せます。
/// `run(localOnly:)` や特定 Peer への送信には使用できません。
public struct RPCBroadcastRequest {
    /// この Method が属する Entity の codingKey
    let entityCodingKey: String
    /// 型消去済みメソッド（エンコード・実行用）
    let method: AnyRPCMethod
    /// 送信の信頼性
    public internal(set) var delivery: RPCDelivery = .reliable

    /// 送信の信頼性を変えたリクエストを返す
    ///
    /// ```swift
    /// rpcModel.run(syncAll: HandEntity.request(.update(pose)).delivery(.unreliable))
    /// ```
    public func delivery(_ delivery: RPCDelivery) -> Self {
        var copy = self
        copy.delivery = delivery
        return copy
    }
}

// MARK: - RPCLocalRequest

/// ローカル実行専用リクエスト（送信先 Peer ID 不要）
///
/// 直接生成せず、`RPCEntity.localRequest(_:)` を使ってください。
/// このリクエストは `run(localOnly:)` にのみ渡せます。
/// ネットワーク送信には使用できません。
public struct RPCLocalRequest {
    /// この Method が属する Entity の codingKey
    let entityCodingKey: String
    /// 型消去済みメソッド（実行用）
    let method: AnyRPCMethod
}

// MARK: - RPCUnicastRequest

/// UnicastMethod リクエスト（送信先 Peer ID 必須）
///
/// 直接生成せず、`RPCEntity.request(_:to:)` を使ってください。
/// このリクエストは `run(remoteOnly:to:)` / `run(sync:)` / `run(syncAll:to:)` に渡せます。
public struct RPCUnicastRequest {
    /// この Method が属する Entity の codingKey
    let entityCodingKey: String
    /// 型消去済みメソッド（エンコード・実行用）
    let method: AnyRPCMethod
    /// 送信先 Peer ID
    let targetPeerId: Int
    /// 送信の信頼性
    public internal(set) var delivery: RPCDelivery = .reliable

    /// 送信の信頼性を変えたリクエストを返す
    public func delivery(_ delivery: RPCDelivery) -> Self {
        var copy = self
        copy.delivery = delivery
        return copy
    }

    /// 送信先だけを変えたリクエストを返す
    func sending(to peerId: Int) -> Self {
        RPCUnicastRequest(
            entityCodingKey: entityCodingKey, method: method, targetPeerId: peerId, delivery: delivery)
    }
}

// MARK: - RPCContext

/// 実行中の RPC についての情報
public enum RPCContext {
    /// 受信した RPC を実行している間だけ入る、送信元の Peer ID
    ///
    /// トランスポートが確認した送信元です（MultipeerConnectivity の接続相手、中継サーバーが付けた Peer ID）。
    /// 自端末で実行している間（`run(localOnly:)` など）は `nil` です。
    /// 引数に入っている Peer ID は送信者が自由に書けるので、送信元の判断にはこちらを使ってください。
    @TaskLocal public static var senderPeerId: Int?
}

// MARK: - RPCEntity factory helpers

extension RPCEntity {
    /// ブロードキャスト用リクエストを生成する
    ///
    /// 生成されるリクエストは `run(remoteOnly:)` / `run(syncAll:)` にのみ渡せます。
    /// 特定 Peer への送信や `run(localOnly:)` には使用できません。
    ///
    /// ```swift
    /// rpcModel.run(syncAll: ChatEntity.request(.sendMessage(.init(text: "hello"))))
    /// ```
    public static func request(_ method: BroadcastMethod) -> RPCBroadcastRequest {
        RPCBroadcastRequest(
            entityCodingKey: codingKey,
            method: AnyRPCMethod(entityKey: codingKey, broadcastMethod: method)
        )
    }

    /// ローカル実行専用リクエストを生成する（送信先 Peer ID 不要）
    ///
    /// 生成されるリクエストは `run(localOnly:)` にのみ渡せます。
    /// ネットワーク送信には使用できません。
    ///
    /// ```swift
    /// rpcModel.run(localOnly: ChatEntity.localRequest(.directMessage(.init(text: "hi", fromPeerId: myId))))
    /// ```
    public static func localRequest(_ method: UnicastMethod) -> RPCLocalRequest {
        RPCLocalRequest(
            entityCodingKey: codingKey,
            method: AnyRPCMethod(entityKey: codingKey, unicastMethod: method)
        )
    }

    /// ユニキャスト用リクエストを生成する（送信先 Peer ID 必須）
    ///
    /// 生成されるリクエストは `run(remoteOnly:to:)`  / `run(sync:)` / `run(syncAll:to:)` に渡せます。
    ///
    /// ```swift
    /// rpcModel.run(remoteOnly: ChatEntity.request(.directMessage(.init(text: "hi")), to: peerId))
    /// ```
    public static func request(_ method: UnicastMethod, to targetPeerId: Int) -> RPCUnicastRequest {
        RPCUnicastRequest(
            entityCodingKey: codingKey,
            method: AnyRPCMethod(entityKey: codingKey, unicastMethod: method),
            targetPeerId: targetPeerId
        )
    }
}

// MARK: - RPCUnicastMultiTarget

/// `run(remoteOnly:toEach:)` / `run(syncAll:toEach:)` / `run(transforming:...)` の
/// 複数 Peer 送信先を指定するための型
///
/// 1 Peer への送信は `run(remoteOnly:)` / `run(remoteOnly:to:)` を使ってください。
public enum RPCUnicastMultiTarget: Sendable {
    /// `peerWrapper.standby` の全 Peer へそれぞれ unicast
    case all
    /// 特定の 1 Peer へ unicast（`transforming` での絞り込み等に使用）
    case peer(Int)
    /// 複数の Peer それぞれへ unicast
    case peers([Int])
}

// MARK: - RPCTransformableUnicastMethod

/// 座標変換に対応した UnicastMethod であることを示すプロトコル
///
/// `run(transforming:_:)` で自動変換させるには、
/// `UnicastMethod` をこのプロトコルに準拠させて `applying(affineMatrix:)` を実装します。
/// 座標フィールドを持たない case は `return self` で対応します。
///
/// ```swift
/// enum UnicastMethod: RPCTransformableUnicastMethod {
///     case moveObject(MoveObjectParam)
///     case ping                          // 座標なし
///
///     func applying(affineMatrix: simd_float4x4) -> Self {
///         switch self {
///         case .moveObject(let p):
///             return .moveObject(.init(matrix: affineMatrix * p.matrix))
///         case .ping:
///             return self
///         }
///     }
/// }
/// ```
@available(*, deprecated, message: "座標は共有空間で送ってください。CoordinateTransforms.sharedMatrix(fromDisplay:) と SharedSpaceRoot を使います")
public protocol RPCTransformableUnicastMethod: RPCUnicastMethod {
    /// アフィン行列を適用した変換済みメソッドを返す（pure function）
    func applying(affineMatrix: simd_float4x4) -> Self
}
