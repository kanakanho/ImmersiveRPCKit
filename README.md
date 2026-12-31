# ImmersiveRPCKit

visionOS アプリ間で型安全に RPC (Remote Procedure Call) を行うための Swift パッケージです。
通信には、同じローカルネットワーク内なら MultipeerConnectivity、インターネット越しなら WebSocket（中継サーバー経由）を使えます。

- **Entity を定義するだけ** で型安全な RPC が利用できます
- `RPCModel` 本体は **変更不要** — Entity の追加は `init(entities:)` に渡すだけ
- **Broadcast / Unicast** を型レベルで区別 — `BroadcastMethod` を特定 Peer へ送るコードはコンパイルエラーになります
- **`run` 1 本で** ローカル実行・リモート送信・座標変換のパターンを使い分けられます
- `RPCModel` は MainActor に縛られず、生成元のアクター上で受信リクエストを処理します
- 通信層（`RPCTransport`）を差し替えても、Entity や `run` のコードは変わりません

## 要件

| 項目     | バージョン |
| -------- | ---------- |
| visionOS | 26.0+      |
| Swift    | 6.2+       |

## インストール

```swift
dependencies: [
    .package(url: "https://github.com/kanakanho/ImmersiveRPCKit.git", from: "0.1.0")
],
targets: [
    .target(name: "YourTarget", dependencies: ["ImmersiveRPCKit"])
]
```

---

## セットアップ

### 1. Entity を定義する

Entity は RPC の「名前空間」です。`BroadcastMethod`（全 Peer へ broadcast）と `UnicastMethod`（特定 Peer へ unicast）を実装します。
片方が不要な場合は `NoMethod<HandlerType>` を typealias します。

```swift
// MARK: - Handler（ビジネスロジックを持つオブジェクト）

@Observable
class ChatHandler {
    var messages: [String] = []

    struct SendMessageParam: Codable { 
        let text: String 
    }

    func send(param: SendMessageParam) -> RPCResult {
        messages.append(param.text)
        return RPCResult()
    }

    struct DirectMessageParam: Codable { 
        let text: String; 
        let fromPeerId: Int 
    }

    func directMessage(param: DirectMessageParam) -> RPCResult {
        messages.append("[DM:\(param.fromPeerId)] \(param.text)")
        return RPCResult()
    }
}

// MARK: - Entity

struct ChatEntity: RPCEntity {
    static let codingKey = "chat"

    // 全 Peer へ broadcast するメソッド
    enum BroadcastMethod: RPCBroadcastMethod {
        typealias Handler = ChatHandler
        case sendMessage(Handler.SendMessageParam)

        func execute(on handler: ChatHandler) -> RPCResult {
            switch self {
            case .sendMessage(let p): return handler.send(text: p.text)
            }
        }
        enum CodingKeys: CodingKey { case sendMessage }
    }

    // 特定 Peer へ unicast するメソッド
    enum UnicastMethod: RPCUnicastMethod {
        typealias Handler = ChatHandler
        case directMessage(Handler.DirectMessageParam)

        func execute(on handler: ChatHandler) -> RPCResult {
            switch self {
            case .directMessage(let p):
                return handler.directMessage(text: p.text, fromPeerId: p.fromPeerId)
            }
        }
        enum CodingKeys: CodingKey { case directMessage }
    }
}
```

### 2. Info.plist に権限を追加する

使うトランスポートに応じて `Info.plist`（または Xcode の Target → Info タブ）に設定を追加します。

#### MultipeerConnectivity（ローカル）を使う場合

ローカルネットワークと Bonjour サービスの権限が必要です。

| Key                              | 値                                                            |
| -------------------------------- | ------------------------------------------------------------- |
| `NSLocalNetworkUsageDescription` | `"近くのデバイスと通信するために使用します"` など任意の説明文 |
| `NSBonjourServices`              | `_<serviceType>._tcp`, `_<serviceType>._udp`                  |

> [!IMPORTANT] **`serviceType` はアプリごとに固有の識別子を使用してください。**  
> `NSBonjourServices` に登録する値は `_<serviceType>._tcp` / `_<serviceType>._udp` の形式で、`PeerManager` の `serviceType` 引数と必ず一致させてください。  
> `serviceType` は **1〜15 文字の ASCII 英数字またはハイフン** で構成する必要があります（MultipeerConnectivity の制約）。  
> デフォルト値は `"ImmersiveRPCKit"` ですが、複数のアプリが同じ `serviceType` を使うと意図しない Peer と接続してしまうため、本番アプリでは固有の値に変更してください。

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>近くのデバイスと通信するために使用します</string>
<key>NSBonjourServices</key>
<array>
    <string>_MyApp._tcp</string>
    <string>_MyApp._udp</string>
</array>
```

#### WebSocket（インターネット経由）を使う場合

- `wss://` のサーバーに接続するなら追加の設定は不要です。
- 中継サーバーが同じ LAN 内にある場合は `NSLocalNetworkUsageDescription` が必要です。
- 開発中に `ws://`（暗号化なし）で LAN 内のサーバーへ接続する場合は、App Transport Security の例外が必要です。本番では `wss://` を使ってください。

```xml
<key>NSAppTransportSecurity</key>
<dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
</dict>
```

### 3. 通信オブジェクトを初期化する

アプリ起動時に以下のオブジェクトを生成し、環境に注入します。

```swift
import ImmersiveRPCKit

@main
struct MyApp: App {
    // 通信の送受信バッファ
    private let sendWrapper    = ExchangeDataWrapper()
    private let receiveWrapper = ExchangeDataWrapper()
    // Peer ID 管理
    private let peerWrapper    = RPCPeerWrapper()

    // 通信層（MultipeerConnectivity または WebSocket）
    private let transport: any RPCTransport

    // Entity ハンドラ（ビジネスロジック）
    private let chatHandler = ChatHandler()

    // RPC モデル
    private let rpcModel: RPCModel

    init() {
        // ローカル: Info.plist の NSBonjourServices に登録した値と一致させる
        let kind: RPCTransportKind = .multipeer(serviceType: "MyApp")
        // インターネット経由の場合:
        // let kind: RPCTransportKind = .webSocket(url: URL(string: "wss://example.com/rpc")!, room: "my-room")
        // 両方を同時に使う場合（前にあるものが優先）:
        // let kind: RPCTransportKind = .hybrid([.multipeer(serviceType: "MyApp"), .webSocket(url: serverURL, room: "my-room")])

        transport = kind.makeTransport(
            sendExchangeDataWrapper: sendWrapper,
            receiveExchangeDataWrapper: receiveWrapper,
            peerWrapper: peerWrapper
        )
        rpcModel = RPCModel(
            sendExchangeDataWrapper: sendWrapper,
            receiveExchangeDataWrapper: receiveWrapper,
            peerWrapper: peerWrapper,
            entities: [
                RPCEntityRegistration<ChatEntity>(handler: chatHandler)
            ]
        )
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(rpcModel)
                .environment(chatHandler)
        }

        ImmersiveSpace(id: "MyImmersiveSpace") {
            MyAppImmersiveView()
        }
    }
}
```

### 4. トランスポートを起動・停止する

`start()` を呼ぶと接続が始まり、接続できた Peer が `peerWrapper.standby` に入ります。

```swift
struct ContentView: View {
    var body: some View {
        // ...
        .onAppear   { transport.start() }
        .onDisappear { transport.stop() }
    }
}
```

| メソッド       | `PeerManager`（MultipeerConnectivity）             | `WebSocketPeerManager`                       | `HybridTransport`        |
| -------------- | -------------------------------------------------- | -------------------------------------------- | ------------------------ |
| `start()`      | Advertise と Browse を始め、近くの Peer と自動接続 | 中継サーバーに接続して `room` に参加         | すべての経路で `start()` |
| `stop()`       | Advertise と Browse を止める（接続は維持）         | サーバーとの接続を閉じる                     | すべての経路で `stop()`  |
| `disconnect()` | Advertise と Browse を止め、すべての Peer との接続を切り、`standby` を空にする | サーバーとの接続を閉じ、`standby` を空にする | すべての経路で `disconnect()` |

`WebSocketPeerManager` は切断されると自動で再接続します。接続状態は `state`（`.disconnected` / `.connecting` / `.connected`）で確認できます。

#### ローカルとインターネット経由を切り替える

同じ `sendWrapper`・`receiveWrapper`・`peerWrapper` と `RPCModel` を使ったまま、トランスポートだけを作り直します。
切り替える前に `disconnect()` を呼んで、古い接続の Peer を `standby` から外してください。

```swift
// transport を var で保持しておく
func switchTransport(to kind: RPCTransportKind) {
    transport.disconnect()
    transport = kind.makeTransport(
        sendExchangeDataWrapper: sendWrapper,
        receiveExchangeDataWrapper: receiveWrapper,
        peerWrapper: peerWrapper
    )
    transport.start()
}
```

> [!NOTE]
> Peer の ID（`RPCPeer.id`）は端末の UUID から計算されるので、どのトランスポートでも同じ値になります。

#### ローカルとインターネット経由を同時に使う

`.hybrid([...])`（`HybridTransport`）を使うと、近くの端末とは MultipeerConnectivity で、離れた端末とは WebSocket で、同時に通信できます。

```swift
transport = RPCTransportKind.hybrid([
    .multipeer(serviceType: "MyApp"),                                   // 優先
    .webSocket(url: URL(string: "wss://example.com/rpc")!, room: "lab"),
]).makeTransport(
    sendExchangeDataWrapper: sendWrapper,
    receiveExchangeDataWrapper: receiveWrapper,
    peerWrapper: peerWrapper
)
transport.start()
```

- 各経路で見つかった端末は `peerWrapper.standby` に 1 件ずつまとまります。同じ端末が両方の経路で見えていても重複しません
- unicast は、宛先が見えている経路のうち配列の前にあるもの（上の例では MC）で送ります。MC が切れても WebSocket で見えていれば、そちらで届きます
- broadcast は、各端末に 1 回だけ届くように経路を振り分けます
- どの経路で送るかは `hybrid.route(for: peerId)?.kind` で確認できます。経路ごとに止めたい場合は `hybrid.routes[i].transport.stop()` を呼びます

> [!NOTE] **MC が切れて WebSocket に切り替わるとき**  
> Peer ID は経路に関係なく同じなので、指合わせの結果はそのまま使えます。相手が WebSocket でも見えていれば、`standby` から消えることもありません。
> ただし、MC が切断を検知するまでの数秒間に MC へ送ったメッセージは失われることがあります。また、切り替わりの前後でメッセージの届く順番が入れ替わることがあります。
> 位置の更新のように上書きされるデータは問題になりにくいですが、一度きりの操作は届いたことを確認する仕組みをアプリ側で用意してください。

> [!TIP] **独自のトランスポートを使う場合**  
> `RPCTransport` に準拠したクラスを作り、`sendWrapper` に書き込まれたデータを他端末へ送り、受け取ったデータを `receiveWrapper` に流し、接続中の Peer を `peerWrapper.standby` に反映すれば、`RPCModel` からそのまま使えます。
> 送信を確実に届けられるなら、`ExchangeData.delivery` は無視して構いません。

---

## 座標共有（SharedCoordinate）を有効にする（オプション）

複数の visionOS デバイス間でワールド座標系を共有したい場合に追加で必要な手順です。
上の「セットアップ」が完了していることが前提です。

### 1. Info.plist に Hand Tracking 権限を追加する

座標取得に手のトラッキングを使用します。

| Key                               | 値                                                        |
| --------------------------------- | --------------------------------------------------------- |
| `NSHandsTrackingUsageDescription` | `"座標共有のために手の位置を使用します"` など任意の説明文 |

```xml
<key>NSHandsTrackingUsageDescription</key>
<string>座標共有のために手の位置を使用します</string>
```

### 2. CoordinateTransforms を追加して RPCModel に登録する

手順 3 の `RPCModel` 初期化コードに追記します。

```diff
struct MyApp: App {
+   private let coordinateTransforms = CoordinateTransforms()

    // RPCModel の entities に追加
    rpcModel = RPCModel(
        sendExchangeDataWrapper: sendWrapper,
        receiveExchangeDataWrapper: receiveWrapper,
        peerWrapper: peerWrapper,
        entities: [
            RPCEntityRegistration<ChatEntity>(handler:  chatHandler),
+           RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms)
        ]
    )
}
```

### 3. ImmersiveSpace を SharedCoordinateImmersiveView でラップする

既存の ImmersiveSpace はそのままで、コンテンツを `SharedCoordinateImmersiveView` で包むだけです。
**新しい ImmersiveSpace を追加しないことが重要です**（座標系が保持されます）。

```diff
var body: some Scene {
    ImmersiveSpace(id: "MyImmersiveSpace") {
-       MyAppImmersiveView()
+       SharedCoordinateImmersiveView(
+           rpcModel: rpcModel,
+           coordinateTransforms: coordinateTransforms
+       ) {
+           MyAppImmersiveView()
+       }
    }
}
```

`CoordinateSession.state` に応じて自動で切り替わります。

| state      |  アプリコンテンツ  | 座標共有 UI（手追跡など） |
| ---------- | :----------------: | :-----------------------: |
| `.initial` |     アクティブ     |          非表示           |
| それ以外   | 非インタラクティブ |        アクティブ         |

### 4. 座標共有の操作 UI を Window に追加する

`TransformationMatrixPreparationView` を操作用の Window として表示します。
この View が座標共有フロー（Peer 選択 → 各自の座標取得 → アフィン行列の計算）を一括で管理します。

```diff
+ TransformationMatrixPreparationView(
+     rpcModel: rpcModel,
+     coordinateTransforms: coordinateTransforms
+ )
```

座標共有が完了すると `coordinateTransforms.affineMatrixs[otherPeerId]` にアフィン行列が格納されます。
また `RPCModel.affineMatrixProvider` に設定されるため、 `run(transforming:)` から自動適用できます。

指先の位置は 6 点（`session.matrixCountLimit`）を集め、各点は約 1 秒間のサンプルから外れ値を除いた平均で決めます。
行列は Umeyama 法（回転 + 平行移動の剛体変換）で求め、残差の RMSE が `session.rmseTolerance`（既定 2 cm）を超える場合は再計測を促します。
RMSE が超えても点数に余裕があるときは、ずれが最も大きい 1 点を除いて再計算します。

---

## リクエスト型

`run` に渡すリクエストは **3 種類** あり、コンパイル時に用途が保証されます。

| 型                    | 生成方法                                           | 用途                                 |
| --------------------- | -------------------------------------------------- | ------------------------------------ |
| `RPCBroadcastRequest` | `Entity.request(_ method: BroadcastMethod)`        | broadcast のみ（特定 Peer 送信不可） |
| `RPCLocalRequest`     | `Entity.localRequest(_ method: UnicastMethod)`     | ローカル実行のみ（`to:` 不要）       |
| `RPCUnicastRequest`   | `Entity.request(_ method: UnicastMethod, to: Int)` | remote unicast・sync                 |

```swift
// BroadcastMethod → RPCBroadcastRequest（特定 Peer への送信には使えない）
let broadcastReq = ChatEntity.request(.sendMessage(.init(text: "hello")))

// UnicastMethod → RPCLocalRequest（to: 不要・ローカル実行専用）
let localReq = ChatEntity.localRequest(.directMessage(.init(text: "hi", fromPeerId: myId)))

// UnicastMethod → RPCUnicastRequest（targetPeerId が必須）
let unicastReq = ChatEntity.request(.directMessage(.init(text: "hi", fromPeerId: myId)), to: remotePeerId)
```

---

## run — メインの API

`run` は **ローカル実行 × ネットワーク送信** の組み合わせをパターン別に提供します。
通常は `run` のみを使用し、`send` を直接呼ぶ必要はありません。

### パターン一覧

| メソッド                                 | リクエスト型                                  | ローカル実行 |     リモート送信     | 戻り値        |
| ---------------------------------------- | --------------------------------------------- | :----------: | :------------------: | ------------- |
| `run(localOnly:)`                        | `RPCLocalRequest`                             |      ✅      |          ❌          | `RPCResult`   |
| `run(remoteOnly:)`                       | `RPCUnicastRequest`                           |      ❌      |  ✅ unicast 1 Peer   | `RPCResult`   |
| `run(remoteOnly:toEach:)`                | `RPCUnicastRequest` + `RPCUnicastMultiTarget` |      ❌      | ✅ unicast 複数 Peer | `[RPCResult]` |
| `run(syncAll:)`                          | `RPCBroadcastRequest`                         |      ✅      |     ✅ broadcast     | `RPCResult`   |
| `run(sync:)`.                            | `RPCUnicastRequest`                           |      ✅      |  ✅ unicast 1 Peer   | `RPCResult`   |
| `run(syncAll:toEach:)`                   | `RPCUnicastRequest` + `RPCUnicastMultiTarget` |      ✅      | ✅ unicast 複数 Peer | `[RPCResult]` |
| `run(transforming:requestFor:)`          | クロージャ `(Int) -> RPCUnicastRequest?`      |      ✅      |      ✅ unicast      | `[RPCResult]` |
| `run(transforming:_:_:affineMatrixFor:)` | `RPCTransformableUnicastMethod`               |      ✅      |      ✅ unicast      | `[RPCResult]` |
| `run(transforming:_:_:)`                 | 同上（`affineMatrixProvider` 使用）           |      ✅      |      ✅ unicast      | `[RPCResult]` |

---

### 送信先パターン早見表

「どの Peer にリクエストを届けたいか」から使う `run` を選べます。

| 自 Peer | 他 Peer（1件） | 他 Peer（複数件） | 使う `run`                                       |
| :-----: | :------------: | :---------------: | ------------------------------------------------ |
|   ✅    |       ❌       |        ❌         | `run(localOnly:)`                                |
|   ❌    |       ✅       |        ❌         | `run(remoteOnly: RPCUnicastRequest)`             |
|   ❌    |       ❌       |        ✅         | `run(remoteOnly:toEach:)`                        |
|   ✅    |       ✅       |        ❌         | `run(sync: RPCUnicastRequest)`                   |
|   ✅    |       ❌       |        ✅         | `run(syncAll:toEach:)`                           |
|   ✅    |       ✅       |        ✅         | `run(syncAll: RPCBroadcastRequest)`              |

> **自 Peer** = ローカルのハンドラを実行する  
> **他 Peer（1件）** = `targetPeerId` で指定した 1 つの Peer へ送信  
> **他 Peer（複数件）** = `RPCUnicastMultiTarget` で指定した複数の Peer へそれぞれ送信

---

### `run(localOnly:)` — ローカルのみ実行

ネットワーク送信は行わず、自端末のハンドラだけを呼びます。
`RPCLocalRequest` を受け取るため `to:` の指定は不要です（`BroadcastMethod` はコンパイルエラー）。

```swift
rpcModel.run(
    localOnly: ChatEntity.localRequest(.directMessage(.init(text: "local echo", fromPeerId: myId)))
)
```

---

### `run(remoteOnly:)` — unicast のみ送信

ローカルのハンドラは呼ばず、`request.targetPeerId` の Peer へ送信します。

```swift
rpcModel.run(
    remoteOnly: ChatEntity.request(.directMessage(.init(text: "hi", fromPeerId: myId)), to: remotePeerId)
)
```

---

### `run(sync:)` — ローカル実行 + unicast

ローカルでも実行し、成功したら `request.targetPeerId` の Peer へ送信します。
**ローカル実行が失敗した場合はネットワーク送信をスキップします。**

```swift
rpcModel.run(
    sync: ChatEntity.request(.directMessage(.init(text: "hi", fromPeerId: myId)), to: remotePeerId)
)
```

---

### `run(remoteOnly:toEach:)` — unicast 複数 Peer 送信

ローカルのハンドラは呼ばず、`toEach` で指定した複数 Peer へそれぞれ送信します。

```swift
rpcModel.run(
    remoteOnly: ChatEntity.request(.directMessage(.init(text: "hi", fromPeerId: myId)), to: 0),
    toEach: .peers([peer1, peer2])
)
```

---

### `run(syncAll:)` — ローカル実行 + broadcast

ローカルでも実行し、成功したら全 Peer へ broadcast します。
**ローカル実行が失敗した場合は broadcast をスキップします。**

```swift
rpcModel.run(
    syncAll: ChatEntity.request(.sendMessage(.init(text: "hello everyone")))
)
```

---

### `run(syncAll:toEach:)` — ローカル実行 + unicast 複数 Peer 送信

ローカルでも実行し、成功したら `toEach` で指定した複数 Peer へそれぞれ送信します。
**ローカル実行が失敗した場合はネットワーク送信をスキップします。**

```swift
rpcModel.run(
    syncAll: ChatEntity.request(.directMessage(.init(text: "hi", fromPeerId: myId)), to: 0),
    toEach: .peers([peer1, peer2])
)
```

---

### `run(transforming:requestFor:)` — クロージャで Peer ごとに変換

`to` で指定した Peer ID を 1 つずつクロージャに渡します。

- `nil` を返した Peer はスキップ
- 自端末（`mine.id`）はローカル実行のみ（送信なし）
- ローカル実行が失敗した場合は以降の送信をスキップ

```swift
rpcModel.run(transforming: .all) { peerId in
    guard let affine = coordinateTransforms.affineMatrix(for: peerId) else { return nil }
    return CoordinateTransformEntity.request(
        .setTransform(.init(peerId: myPeerId, matrix: affine * localMatrix)),
        to: peerId
    )
}
```

---

### `run(transforming:_:_:affineMatrixFor:)` — アフィン行列を自動適用

`UnicastMethod` が `RPCTransformableUnicastMethod` に準拠していれば、
`applying(affineMatrix:)` に自動でアフィン行列を渡して変換した上で各 Peer へ送信します。

```swift
rpcModel.run(
    transforming: .all,
    ObjectEntity.self,
    .move(.init(matrix: localMatrix))
) { peerId in
    coordinateTransforms.affineMatrix(for: peerId)
}
```

`affineMatrixProvider` をあらかじめセットすれば、プロバイダ引数を省略できます。

> [!NOTE] **`SharedCoordinateImmersiveView` を使用している場合は自動設定されます。** 手動でセットする必要はありません。

`SharedCoordinateImmersiveView` を使わない場合は、手動でセットしてください。

`affineMatrixProvider` の指定

```swift
rpcModel.affineMatrixProvider = { peerId in
    coordinateTransforms.affineMatrix(for: peerId)
}
```

`affineMatrixProvider` 自動適用時の呼び出し

```swift
rpcModel.run(transforming: .all, ObjectEntity.self, .move(.init(matrix: localMatrix)))
```

#### `RPCTransformableUnicastMethod` の実装

```swift
enum UnicastMethod: RPCTransformableUnicastMethod {
    typealias Handler = ObjectHandler
    case move(MoveParam)
    struct MoveParam: Codable { let matrix: simd_float4x4 }

    func execute(on handler: ObjectHandler) -> RPCResult {
        switch self {
        case .move(let p): return handler.move(matrix: p.matrix)
        }
    }

    // アフィン行列を適用して変換済みメソッドを返す
    func applying(affineMatrix: simd_float4x4) -> Self {
        switch self {
        case .move(let p): return .move(.init(matrix: affineMatrix * p.matrix))
        }
    }

    enum CodingKeys: CodingKey { case move }
}
```

---

## RPCUnicastMultiTarget — 複数 Peer 送信先の指定

`run(remoteOnly:toEach:)` / `run(syncAll:toEach:)` / `run(transforming:...)` の複数 Peer 送信に渡します。
1 Peer への送信は `run(remoteOnly:)` / `run(sync:)` を使ってください。

| 値              | 送信先                                                     |
| --------------- | ---------------------------------------------------------- |
| `.all`          | `peerWrapper.standby` の全 Peer へそれぞれ unicast         |
| `.peer(Int)`    | 特定の 1 Peer（`transforming` での絞り込み等に使用）       |
| `.peers([Int])` | 複数の Peer それぞれへ unicast                             |

---

## 送信の信頼性

送信は既定で **確実に、送った順に** 届きます（MultipeerConnectivity の `.reliable`）。
手の位置のように高頻度で送り、次の値ですぐ上書きされる更新は、`.delivery(.unreliable)` で再送しない送り方を選べます。

```swift
rpcModel.run(syncAll: HandEntity.request(.update(pose)).delivery(.unreliable))
```

`.unreliable` が効くのは MultipeerConnectivity だけです。WebSocket は常に確実に届けます。

---

## 受信

受信は **自動**です。`RPCModel` は `receiveExchangeDataWrapper` を監視し、
デコードしたリクエストに対応するハンドラの `execute(on:)` を自動で呼び出します。

```swift
// chatHandler.messages が更新されると @Observable で View が再描画される
Text(chatHandler.messages.last ?? "")
```

---

## 実行されるアクター

`RPCModel` は特定のアクターに束縛されません。受信したリクエストのハンドラは、
`RPCModel` を生成したアクター上で実行されます（SwiftUI の View などから生成した場合は MainActor）。
`run` 系メソッドも同じアクターから呼び出してください。

---

## 組み込み Entity

`RPCModel` は以下の内部 Entity を自動で登録します。ユーザーが意識する必要はありません。

| Entity         | codingKey | 動作                               |
| -------------- | --------- | ---------------------------------- |
| `ErrorEntitiy` | `"error"` | エラー受信時にコンソールへログ出力 |

---

## アーキテクチャ

```
呼び出し元
  │
  │  run(localOnly:)               → ローカル execute のみ（RPCLocalRequest 専用・to: 不要）
  │  run(remoteOnly:)              → unicast 1 Peer send のみ → RPCResult
  │  run(remoteOnly:toEach:)       → unicast 複数 Peer send のみ → [RPCResult]
  │  run(syncAll:)                 → ローカル execute + broadcast send
  │  run(sync:)                    → ローカル execute + unicast 1 Peer send → RPCResult
  │  run(syncAll:toEach:)          → ローカル execute + unicast 複数 Peer send → [RPCResult]
  │  run(transforming:requestFor:) → ローカル execute + Peer ごとに変換して unicast send
  │  run(transforming:_:_:...)     → ローカル execute + アフィン自動適用して unicast send
  │
  ▼
RPCModel
  ├─ ローカル実行:  MethodRegistry → handler.execute(on:)
  └─ ネットワーク: JSON エンコード → ExchangeDataWrapper → RPCTransport
                                                              │  ├─ PeerManager（MultipeerConnectivity）
                                                              │  └─ WebSocketPeerManager（中継サーバー経由）
                                                              ▼
                                                         受信側 RPCModel
                                                           MethodRegistry → handler.execute(on:)
                                                           失敗 → Error 自動送信
```

---

## JSON ワイヤーフォーマット（参考）

```json
{
  "id": "<UUID>",
  "peerId": 12345,
  "method": {
    "<entityCodingKey>": {
      "b": { "<methodCase>": { ...params... } }
    }
  }
}
```

- `"b"` キー → `BroadcastMethod`
- `"u"` キー → `UnicastMethod`

---

## 以前のバージョンからの移行

Peer の管理を MultipeerConnectivity から切り離したため、次の名前が変わりました。古い名前は deprecated として残っています。

| 以前                                     | 現在                                   |
| ---------------------------------------- | -------------------------------------- |
| `MCPeerIDUUIDWrapper`                    | `RPCPeerWrapper`                       |
| `mine` / `standby` の型 `MCPeerID`       | `RPCPeer`                              |
| `peer.hash`                              | `peer.id`                              |
| `RPCModel(..., mcPeerIDUUIDWrapper:)`    | `RPCModel(..., peerWrapper:)`          |
| `rpcModel.mcPeerIDUUIDWrapper`           | `rpcModel.peerWrapper`                 |
| `PeerManager(..., mcPeerIDUUIDWrapper:)` | `PeerManager(..., peerWrapper:)`       |
| `ExchangeData.mcPeerId`                  | `ExchangeData.peerId`                  |

`RPCPeer.id` は UUID 文字列から計算した値（FNV-1a）で、以前の `MCPeerID.hash` とは値が異なります。
