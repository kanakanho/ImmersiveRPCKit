//
//  PeerHandshake.swift
//  ImmersiveRPCKit
//

import Foundation

/// MultipeerConnectivity で、同じ key を名乗る別の端末による乗っ取りを防ぐ
///
/// `MCPeerID.displayName`（= key）は相手が自由に決められます。そこで接続の直後に、
/// 端末ごとの秘密の値（`RPCPeerWrapper.handshakeSecret`）を送り合います（hello）。
/// - その key の接続がまだなければ、hello を送ってきた接続を受け入れ、秘密の値を覚える
/// - その key の接続がすでにあれば、同じ秘密の値を持つ接続だけが置き換えられる（本人の再接続）
///
/// 中継サーバーの `resumeToken` と同じ考え方で、接続が切れればその key は空きます。
/// MCSession は暗号化されているので、秘密の値が他の端末に見えることはありません。
struct PeerHandshake<Connection: Hashable> {
    enum Decision: Equatable {
        /// 受け入れる。同じ key の古い接続があれば `replacing` に入る
        case accept(replacing: Connection?)
        /// 別の端末が同じ key を名乗っているので受け入れない
        case reject
    }

    /// hello の先頭に付けるバイト列（RPC 本体の JSON は `{` で始まるので重ならない）
    static var magic: Data { Data([0x00, 0x49, 0x52, 0x4b, 0x48]) }  // "\0IRKH"

    /// 送る hello を作る
    static func hello(secret: String) -> Data {
        magic + Data(secret.utf8)
    }

    /// hello なら秘密の値を返す。RPC のデータなら `nil`
    static func secret(fromHello data: Data) -> String? {
        guard data.starts(with: magic) else { return nil }
        return String(decoding: data.dropFirst(magic.count), as: UTF8.self)
    }

    private var accepted: [String: (connection: Connection, secret: String)] = [:]

    /// hello を受け取ったときに、その接続を受け入れるか決める
    mutating func receiveHello(key: String, secret: String, from connection: Connection) -> Decision {
        if let current = accepted[key] {
            if current.connection == connection {
                return .accept(replacing: nil)
            }
            guard current.secret == secret else { return .reject }
            accepted[key] = (connection, secret)
            return .accept(replacing: current.connection)
        }
        accepted[key] = (connection, secret)
        return .accept(replacing: nil)
    }

    /// 受け入れ済みの接続か（受け入れ前や、拒否した接続からの RPC は捨てる）
    func isAccepted(_ connection: Connection, key: String) -> Bool {
        accepted[key]?.connection == connection
    }

    /// 接続が切れた。受け入れ済みの接続だった場合だけ `true` を返し、その key を空ける
    mutating func disconnected(_ connection: Connection, key: String) -> Bool {
        guard accepted[key]?.connection == connection else { return false }
        accepted[key] = nil
        return true
    }

    mutating func removeAll() {
        accepted.removeAll()
    }
}
