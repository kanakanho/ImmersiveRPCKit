//
//  RPCPeerWrapper.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

import Foundation
import Observation

// MARK: - RPCPeer

/// トランスポートに依存しない Peer の識別子
///
/// `key` は端末ごとに一意な文字列（通常は UUID 文字列）です。
/// `id` は `key` から決定的に計算される整数で、すべての端末で同じ値になります。
/// RPC の宛先指定（`RPCUnicastRequest.targetPeerId` など）にはこの `id` を使います。
public struct RPCPeer: Hashable, Sendable, Identifiable {
    /// 端末ごとに一意な文字列（MultipeerConnectivity では `MCPeerID.displayName`、WebSocket ではサーバーに通知する ID）
    public let key: String
    /// 表示用の名前
    public let displayName: String
    /// `key` から計算した、全端末で共通の整数 ID（0 は broadcast 用に予約）
    public let id: Int

    public init(key: String, displayName: String? = nil) {
        self.key = key
        self.displayName = displayName ?? key
        self.id = RPCPeer.stableID(for: key)
    }

    public static func == (lhs: RPCPeer, rhs: RPCPeer) -> Bool { lhs.key == rhs.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }

    /// 文字列から全端末で同じ値になる整数 ID を計算する（FNV-1a 64bit）
    ///
    /// Swift の `hashValue` はプロセスごとにシードが変わるため使えません。
    /// 結果は下位 53 ビットに丸めます。JavaScript の数値（`Number.MAX_SAFE_INTEGER` = 2^53 - 1）でも
    /// 誤差なく扱えるようにするためです。broadcast 用の 0 は避けます。
    public static func stableID(for key: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let truncated = Int(truncatingIfNeeded: hash & 0x001f_ffff_ffff_ffff)
        return truncated == 0 ? 1 : truncated
    }
}

// MARK: - RPCPeerWrapper

/// 各端末の接続状況を管理するラッパー
@available(visionOS 26.0, *)
@Observable
public class RPCPeerWrapper {
    /// 自身の id
    public let myId: UUID
    /// 自身の Peer
    public var mine: RPCPeer
    /// 通信可能な Peer
    public var standby: [RPCPeer] = [] {
        didSet {
            for observer in standbyObservers { observer() }
        }
    }

    /// `standby` が変わったときに呼ばれる処理（`HybridTransport` や共有空間の公開で使う）
    @ObservationIgnored private var standbyObservers: [() -> Void] = []
    /// 中継サーバーごとの再接続用トークン（同じ自端末を表すラッパー同士で共有する）
    @ObservationIgnored let resumeTokens: ResumeTokenStore
    /// MultipeerConnectivity の接続直後に送る、自端末だけが知る値（`PeerHandshake`）
    @ObservationIgnored let handshakeSecret: String

    /// `standby` が変わるたびに `handler` を呼ぶ
    func addStandbyObserver(_ handler: @escaping () -> Void) {
        standbyObservers.append(handler)
    }

    /// - Parameter displayName: 表示名。省略時は UUID 文字列（MultipeerConnectivity では常に UUID 文字列が使われます）
    public init(displayName: String? = nil) {
        self.myId = UUID()
        self.mine = RPCPeer(key: myId.uuidString, displayName: displayName)
        self.resumeTokens = ResumeTokenStore()
        self.handshakeSecret = UUID().uuidString
    }

    /// `other` と同じ自端末の情報を持ち、`standby` は空のラッパーを作る
    init(sharingIdentityWith other: RPCPeerWrapper) {
        self.myId = other.myId
        self.mine = other.mine
        self.resumeTokens = other.resumeTokens
        self.handshakeSecret = other.handshakeSecret
    }

    /// 同じ key を名乗るだけの別の端末を作る（再接続用トークンや hello の秘密の値は共有しない。テスト用）
    init(impersonating other: RPCPeerWrapper) {
        self.myId = other.myId
        self.mine = other.mine
        self.resumeTokens = ResumeTokenStore()
        self.handshakeSecret = UUID().uuidString
    }

    /// `key` が一致する Peer がいなければ追加する
    public func add(_ peer: RPCPeer) {
        guard !standby.contains(peer) else { return }
        standby.append(peer)
    }

    public func remove(_ peer: RPCPeer) {
        standby.removeAll { $0 == peer }
    }

    public func remove(key: String) {
        standby.removeAll { $0.key == key }
    }

    public func removeAll() {
        standby.removeAll()
    }

    /// 整数 ID から Peer を探す
    public func peer(for id: Int) -> RPCPeer? {
        standby.first { $0.id == id }
    }
}

/// 中継サーバーが発行した再接続用トークンの置き場所
///
/// `WebSocketPeerManager` を切断したり作り直したりしても、同じ自端末なら同じトークンで参加し直せるようにする。
final class ResumeTokenStore {
    private var tokens: [String: String] = [:]

    subscript(server: String) -> String? {
        get { tokens[server] }
        set { tokens[server] = newValue }
    }
}

@available(visionOS 26.0, *)
@available(*, deprecated, renamed: "RPCPeerWrapper")
public typealias MCPeerIDUUIDWrapper = RPCPeerWrapper
