//
//  WebSocketPeerManager.swift
//  ImmersiveRPCKit
//

import Foundation
import Observation

/// WebSocket を使ったトランスポート（中継サーバー経由でインターネット越しに通信）
///
/// 同じ `room` に参加した端末同士で RPC をやり取りします。
/// 中継サーバーの実装例はリポジトリの `Server/` にあります。
///
/// ```swift
/// let transport = WebSocketPeerManager(
///     url: URL(string: "wss://example.com/rpc")!,
///     room: "lab",
///     sendExchangeDataWrapper: send,
///     receiveExchangeDataWrapper: receive,
///     peerWrapper: peers
/// )
/// transport.start()
/// ```
///
/// ## 通信形式
/// 型定義は `Server/protocol.d.ts`、フレームの読み書きの実装は `Server/frame.ts` にあります。
///
/// **テキストフレーム**（制御メッセージの JSON）
/// - 端末 → サーバー: `{"type":"join","room":"lab","peer":{"key":"<UUID>","displayName":"..."},"resumeToken":"...","auth":"..."}`
///   （`resumeToken` は前回の `welcome` で受け取った値。同じ key の古い接続を置き換えるのに使う）
/// - サーバー → 端末
///   - `{"type":"welcome","you":{...},"peers":[{"key":"...","displayName":"...","id":123}],"resumeToken":"..."}`
///   - `{"type":"peerJoined","peer":{...}}` / `{"type":"peerLeft","key":"...","id":123}`
///   - `{"type":"error","message":"..."}`
///
/// **バイナリフレーム**（RPC の送受信。数値はビッグエンディアン）
///
/// | 位置   | 長さ   | 内容                                                         |
/// | ------ | ------ | ------------------------------------------------------------ |
/// | 0      | 1 byte | 種別: `0x01` = 端末 → サーバー、`0x02` = サーバー → 端末     |
/// | 1 〜 8 | 8 byte | Peer ID: `0x01` では宛先（0 = room 内の全員）、`0x02` では送信元 |
/// | 9 〜   | 残り   | `RequestSchema` の JSON                                      |
///
/// サーバーは先頭 9 バイトだけを読み、RPC 本体には触れずに転送します。
@available(visionOS 26.0, *)
@MainActor
@Observable
public final class WebSocketPeerManager: RPCTransport {
    public enum ConnectionState: Sendable, Equatable {
        case disconnected
        case connecting
        case connected
    }

    /// サーバーとの接続状態
    public private(set) var state: ConnectionState = .disconnected

    public let url: URL
    public let room: String
    /// join の `auth` に入れて送る認証情報（サーバーの `authenticate` で確認される）
    @ObservationIgnored public var authToken: String?
    /// 再接続の待ち時間の上限（秒）
    @ObservationIgnored public var maxReconnectDelay: TimeInterval = 10
    /// ping を送る間隔（秒）
    @ObservationIgnored public var pingInterval: TimeInterval = 10

    @ObservationIgnored private let sendExchangeDataWrapper: ExchangeDataWrapper
    @ObservationIgnored private let receiveExchangeDataWrapper: ExchangeDataWrapper
    @ObservationIgnored private let peerWrapper: RPCPeerWrapper
    @ObservationIgnored private let urlSession: URLSession

    @ObservationIgnored private var webSocketTask: URLSessionWebSocketTask?
    @ObservationIgnored private var sendStreamTask: Task<Void, Never>?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var reconnectAttempt = 0
    /// 古い接続からのコールバックを無視するための世代番号
    @ObservationIgnored private var generation = 0
    /// このトランスポート経由で接続している Peer の key
    @ObservationIgnored private var remoteKeys: Set<String> = []
    /// 前回の welcome で受け取った再接続用の値（同じ key の古い接続を置き換えるのに使う）
    ///
    /// `peerWrapper` に URL と room ごとに保存するので、切断や作り直しをしても引き継がれる。
    var resumeToken: String? {
        get { peerWrapper.resumeTokens[resumeTokenKey] }
        set { peerWrapper.resumeTokens[resumeTokenKey] = newValue }
    }
    private var resumeTokenKey: String { "\(url.absoluteString)#\(room)" }

    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        url: URL,
        room: String = "default",
        sendExchangeDataWrapper: ExchangeDataWrapper,
        receiveExchangeDataWrapper: ExchangeDataWrapper,
        peerWrapper: RPCPeerWrapper,
        authToken: String? = nil,
        urlSession: URLSession = URLSession(configuration: .default)
    ) {
        self.url = url
        self.room = room
        self.authToken = authToken
        self.sendExchangeDataWrapper = sendExchangeDataWrapper
        self.receiveExchangeDataWrapper = receiveExchangeDataWrapper
        self.peerWrapper = peerWrapper
        self.urlSession = urlSession

        startSendStreamListener()
    }

    deinit {
        sendStreamTask?.cancel()
        receiveTask?.cancel()
        pingTask?.cancel()
        reconnectTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
    }

    // MARK: - RPCTransport

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        reconnectAttempt = 0
        connect()
    }

    /// WebSocket では `disconnect()` と同じく接続を閉じます
    public func stop() {
        disconnect()
    }

    public func disconnect() {
        isRunning = false
        reconnectTask?.cancel()
        reconnectTask = nil
        // resumeToken は消さない。サーバーが古い接続の切断にまだ気づいていなくても、本人として参加し直せるようにする
        tearDown(closeCode: .normalClosure)
    }

    // MARK: - Connection

    private func connect() {
        guard isRunning else { return }
        generation += 1
        let currentGeneration = generation

        let task = urlSession.webSocketTask(with: url)
        webSocketTask = task
        state = .connecting
        task.resume()

        let me = peerWrapper.mine
        send(
            WireEnvelope(
                type: .join, room: room, peer: WirePeer(key: me.key, displayName: me.displayName),
                resumeToken: resumeToken, auth: authToken),
            on: task
        )

        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await task.receive()
                } catch {
                    guard let self, self.generation == currentGeneration else { return }
                    self.connectionLost(error)
                    return
                }
                guard let self, self.generation == currentGeneration else { return }
                self.handle(message)
            }
        }

        let interval = pingInterval
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                let error: (any Error)? = await withCheckedContinuation { continuation in
                    task.sendPing { continuation.resume(returning: $0) }
                }
                guard let self, self.generation == currentGeneration else { return }
                if let error {
                    self.connectionLost(error)
                    return
                }
            }
        }
    }

    private func connectionLost(_ error: Error) {
        print("[ImmersiveRPCKit] WebSocket disconnected: \(error.localizedDescription)")
        tearDown(closeCode: .abnormalClosure)
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard isRunning else { return }
        let delay = min(0.5 * pow(2, Double(reconnectAttempt)), maxReconnectDelay)
        reconnectAttempt += 1
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.connect()
        }
    }

    /// 現在の接続を閉じ、この接続で見えていた Peer を `standby` から外す
    private func tearDown(closeCode: URLSessionWebSocketTask.CloseCode) {
        generation += 1
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        webSocketTask?.cancel(with: closeCode, reason: nil)
        webSocketTask = nil
        for key in remoteKeys {
            peerWrapper.remove(key: key)
        }
        remoteKeys.removeAll()
        state = .disconnected
    }

    // MARK: - Receive

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .data(let binary):
            // RPC の受信
            guard let frame = WireFrame(decoding: binary), frame.kind == .deliver else {
                print("[ImmersiveRPCKit] Invalid WebSocket frame")
                return
            }
            // 送信元はサーバーが付けた Peer ID（端末が名乗った値ではない）
            receiveExchangeDataWrapper.setData(frame.payload, from: frame.peerId)
        case .string(let text):
            handleControl(Data(text.utf8))
        @unknown default:
            return
        }
    }

    /// 制御メッセージ（テキストフレームの JSON）を処理する
    private func handleControl(_ data: Data) {
        guard let envelope = try? decoder.decode(WireEnvelope.self, from: data) else {
            print("[ImmersiveRPCKit] Failed to decode WebSocket message")
            return
        }

        switch envelope.type {
        case .welcome:
            state = .connected
            reconnectAttempt = 0
            resumeToken = envelope.resumeToken
            for peer in envelope.peers ?? [] {
                addRemote(peer)
            }
        case .peerJoined:
            if let peer = envelope.peer {
                addRemote(peer)
            }
        case .peerLeft:
            if let key = envelope.key {
                remoteKeys.remove(key)
                peerWrapper.remove(key: key)
            }
        case .error:
            print("[ImmersiveRPCKit] WebSocket server error: \(envelope.message ?? "")")
            if envelope.message == "unauthorized" {
                // 認証情報が違うので、接続し直しても参加できない
                disconnect()
            }
        case .join:
            break
        }
    }

    private func addRemote(_ peer: WirePeer) {
        guard peer.key != peerWrapper.mine.key else { return }
        let rpcPeer = RPCPeer(key: peer.key, displayName: peer.displayName)
        if let id = peer.id, id != rpcPeer.id {
            print("[ImmersiveRPCKit] Peer ID mismatch for \(peer.key): server=\(id), local=\(rpcPeer.id)")
        }
        remoteKeys.insert(peer.key)
        peerWrapper.add(rpcPeer)
    }

    // MARK: - Send

    private func startSendStreamListener() {
        let stream = sendExchangeDataWrapper.stream
        sendStreamTask = Task { [weak self] in
            for await value in stream {
                guard !Task.isCancelled, let self else { break }
                self.sendExchangeDataDidChange(value)
            }
        }
    }

    func sendExchangeDataDidChange(_ exchangeData: ExchangeData) {
        guard state == .connected, let task = webSocketTask else {
            print("[ImmersiveRPCKit] WebSocket is not connected. Message dropped.")
            return
        }
        if exchangeData.peerId != 0 {
            guard let peer = peerWrapper.peer(for: exchangeData.peerId), remoteKeys.contains(peer.key) else {
                print("Error: PeerID not found")
                return
            }
        }
        // RPC 本体（JSON の Data）はそのまま、先頭に宛先を付けてバイナリフレームで送る
        let frame = WireFrame(kind: .send, peerId: exchangeData.peerId, payload: exchangeData.data)
        send(.data(frame.encoded()), on: task)
    }

    private func send(_ envelope: WireEnvelope, on task: URLSessionWebSocketTask) {
        guard let data = try? encoder.encode(envelope) else { return }
        send(.string(String(decoding: data, as: UTF8.self)), on: task)
    }

    private func send(_ message: URLSessionWebSocketTask.Message, on task: URLSessionWebSocketTask) {
        // completionHandler 版は呼び出し順に送信されるため、メッセージの順序が保たれる
        task.send(message) { error in
            if let error {
                print("[ImmersiveRPCKit] WebSocket send failed: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Wire format

/// 端末の情報
struct WirePeer: Codable, Equatable {
    let key: String
    let displayName: String?
    /// サーバーが `key` から計算した Peer ID（サーバー → 端末のときだけ入る）
    let id: Int?

    init(key: String, displayName: String?, id: Int? = nil) {
        self.key = key
        self.displayName = displayName
        self.id = id
    }
}

/// 制御メッセージ（テキストフレームの JSON）
struct WireEnvelope: Codable, Equatable {
    enum Kind: String, Codable {
        case join, welcome, peerJoined, peerLeft, error
    }

    var type: Kind
    var room: String?
    var peer: WirePeer?
    var you: WirePeer?
    var peers: [WirePeer]?
    var key: String?
    var id: Int?
    var message: String?
    var resumeToken: String?
    var auth: String?

    init(
        type: Kind, room: String? = nil, peer: WirePeer? = nil, you: WirePeer? = nil,
        peers: [WirePeer]? = nil, key: String? = nil, id: Int? = nil, message: String? = nil,
        resumeToken: String? = nil, auth: String? = nil
    ) {
        self.resumeToken = resumeToken
        self.auth = auth
        self.type = type
        self.room = room
        self.peer = peer
        self.you = you
        self.peers = peers
        self.key = key
        self.id = id
        self.message = message
    }
}

/// RPC を運ぶバイナリフレーム
///
/// `[種別 1 byte][Peer ID 8 byte（ビッグエンディアン）][RPC 本体]`
struct WireFrame: Equatable {
    enum Kind: UInt8 {
        /// 端末 → サーバー（Peer ID は宛先。0 なら room 内の全員）
        case send = 0x01
        /// サーバー → 端末（Peer ID は送信元）
        case deliver = 0x02
    }

    static let headerLength = 9

    let kind: Kind
    let peerId: Int
    let payload: Data

    init(kind: Kind, peerId: Int, payload: Data) {
        self.kind = kind
        self.peerId = peerId
        self.payload = payload
    }

    /// 不正なフレームなら `nil`
    init?(decoding data: Data) {
        guard data.count >= Self.headerLength else { return nil }
        let bytes = [UInt8](data.prefix(Self.headerLength))
        guard let kind = Kind(rawValue: bytes[0]) else { return nil }
        let rawId = bytes[1...].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard rawId <= UInt64(Int64.max) else { return nil }
        self.kind = kind
        self.peerId = Int(rawId)
        self.payload = Data(data.dropFirst(Self.headerLength))
    }

    func encoded() -> Data {
        var data = Data(capacity: Self.headerLength + payload.count)
        data.append(kind.rawValue)
        withUnsafeBytes(of: UInt64(peerId).bigEndian) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }
}
