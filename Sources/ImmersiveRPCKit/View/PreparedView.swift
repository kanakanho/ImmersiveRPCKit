//
//  SwiftUIView.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/28.
//

import SwiftUI

struct PreparedView: View {
    private var rpcModel: RPCModel
    var coordinateTransforms: CoordinateTransforms

    init(rpcModel: RPCModel, coordinateTransforms: CoordinateTransforms) {
        self.rpcModel = rpcModel
        self.coordinateTransforms = coordinateTransforms
    }

    var body: some View {
        VStack {
            Text("設定を完了しました").font(.title)
            Text(coordinateTransforms.session.affineMatrixAtoB.debugDescription)
            Button(action: {
                returnToInitial()
            }) {
                Text("最初の画面に戻る")
            }
        }
    }

    /// session を初期化して InitialView に戻る。計算済みの affineMatrixs は保持される
    private func returnToInitial() {
        _ = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(.resetPeer))
    }
}

#Preview {
    let send = ExchangeDataWrapper()
    let receive = ExchangeDataWrapper()
    let peers = MCPeerIDUUIDWrapper()
    let coordinateTransforms = CoordinateTransforms()

    PreparedView(
        rpcModel: RPCModel(
            sendExchangeDataWrapper: send,
            receiveExchangeDataWrapper: receive,
            mcPeerIDUUIDWrapper: peers,
            entities: [RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms)]
        ),
        coordinateTransforms: coordinateTransforms
    )
}
