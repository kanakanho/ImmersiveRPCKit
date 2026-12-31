//
//  ConfirmView.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/25.
//

import SwiftUI

struct ConfirmView: View {
    private var rpcModel: RPCModel
    private var coordinateTransforms: CoordinateTransforms
    @State private var errorMessage = ""

    init(rpcModel: RPCModel, coordinateTransforms: CoordinateTransforms) {
        self.rpcModel = rpcModel
        self.coordinateTransforms = coordinateTransforms
    }

    var body: some View {
        VStack {
            Text("A").font(.title)
            Text(coordinateTransforms.session.A.description)

            Text("B").font(.title)
            Text(coordinateTransforms.session.B.description)

            if let quality = coordinateTransforms.evaluateRegistration()?.quality {
                Text("位置合わせの誤差 (RMSE): \(millimeters(quality.rmse)) mm / 最大 \(millimeters(quality.maxResidual)) mm")
                if !quality.excludedIndices.isEmpty {
                    Text("ずれが大きい \(quality.excludedIndices.map { "\($0 + 1)" }.joined(separator: ", ")) 点目を除いて計算しました")
                        .foregroundColor(.orange)
                }
            }

            Button(action: {
                prepared()
            }) {
                Text("設定を完了する")
            }

            if !errorMessage.isEmpty {
                Text(errorMessage).foregroundColor(.red)
                Button(action: {
                    returnToInitial()
                }) {
                    Text("設定をやめる")
                }
            }
        }
    }

    private func millimeters(_ meters: Double) -> String {
        String(format: "%.1f", meters * 1000)
    }

    private func prepared() {
        let clacAffineMatrixAtoBRPCResult = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(.clacAffineMatrix))
        if case .failure(let e) = clacAffineMatrixAtoBRPCResult {
            errorMessage = e.message
            return
        }

        let setAffineMatrixRPCResult = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(.setAffineMatrix))
        if case .failure(let e) = setAffineMatrixRPCResult {
            errorMessage = e.message
            return
        }

        let setStateRPCResult = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(.setState(.init(state: .prepared))))
        if case .failure(let e) = setStateRPCResult {
            errorMessage = e.message
        }
    }

    private func returnToInitial() {
        _ = rpcModel.run(localOnly: CoordinateTransformEntity.localRequest(.resetPeer))
    }
}

#Preview {
    let send = ExchangeDataWrapper()
    let receive = ExchangeDataWrapper()
    let peers = RPCPeerWrapper()
    let coordinateTransforms = CoordinateTransforms()

    ConfirmView(
        rpcModel: RPCModel(
            sendExchangeDataWrapper: send,
            receiveExchangeDataWrapper: receive,
            peerWrapper: peers,
            entities: [RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms)]
        ),
        coordinateTransforms: coordinateTransforms
    )
}
