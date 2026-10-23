//
//  SelectingPeerView.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

import SwiftUI

struct SelectingPeerView: View {
    private var rpcModel: RPCModel
    @State var selectedPeerId: UUID?
    @State private var errorMessage: String = ""

    init(rpcModel: RPCModel) {
        self.rpcModel = rpcModel
    }

    var body: some View {
        VStack {
            Text("2. 近くにいる人を選択").font(.title)
            Divider()
            Picker("", selection: $selectedPeerId) {
                Text("選ぶ").tag(nil as UUID?)
                ForEach(rpcModel.peerDirectory.connectedPeerIds, id: \.self) { peerId in
                    Text(peerId.uuidString).tag(peerId as UUID?)
                }
            }
            Spacer()
            Button(action: {
                confirmSelectClient()
            }) {
                Text("選択した相手を確定")
            }

            Spacer()

            if !errorMessage.isEmpty {
                Text(errorMessage).foregroundColor(.red)
            }
            Button(action: {
                returnToInitial()
            }) {
                Text("設定をやめる")
            }
        }
    }

    private func confirmSelectClient() {
        if let selectedPeerId {
            // 通信相手の peerId の登録
            let initPeerRPCResult = rpcModel.run(
                localOnly: CoordinateTransformEntity.localRequest(.initOtherPeer(.init(peerId: selectedPeerId)))
            )
            if case .failure(let e) = initPeerRPCResult {
                errorMessage = e.message
                return
            }

            // UUID 文字列の辞書順でホストを決定
            let isHost = rpcModel.peerDirectory.localPeerId.uuidString > selectedPeerId.uuidString
            let nextState: CoordinateTransforms.CoordinateSession.PreparationState = isHost ? .getTransformMatrixHost : .getTransformMatrixClient
            // 次の画面に遷移する
            let setStateRPCResult = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(.setState(.init(state: nextState))))
            if case .failure(let e) = setStateRPCResult {
                errorMessage = e.message
            }
        }
    }

    private func returnToInitial() {
        _ = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(.resetPeer))
    }
}

#Preview {
    let send = ExchangeDataWrapper()
    let receive = ExchangeDataWrapper()
    let peers = PeerDirectory()
    let coordinateTransforms = CoordinateTransforms()

    SelectingPeerView(
        rpcModel: RPCModel(
            sendExchangeDataWrapper: send,
            receiveExchangeDataWrapper: receive,
            peerDirectory: peers,
            entities: [RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms)]
        )
    )
}
