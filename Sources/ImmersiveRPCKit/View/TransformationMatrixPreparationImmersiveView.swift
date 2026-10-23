//
//  SwiftUIView.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/03/27.
//

import ARKit
import RealityKit
import SwiftUI

struct TransformationMatrixPreparationImmersiveView: View {
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.openWindow) private var openWindow: OpenWindowAction

    private var rpcModel: RPCModel
    private var coordinateTransforms: CoordinateTransforms

    @State private var rootEntity = Entity()
    @State private var indexFingerTipAnchor = AnchorEntity()
    @State private var rightFingerEntity: ModelEntity = .generateSphere(name: "R", color: SimpleMaterial.Color.white)
    @State private var indexFingerTipGuideBall: ModelEntity = .generateSphere(name: "indexFingerTipGuideBall", color: UIColor(red: 0.0, green: 1.0, blue: 0.0, alpha: 0.4), radius: 0.02)

    init(rpcModel: RPCModel, coordinateTransforms: CoordinateTransforms) {
        self.rpcModel = rpcModel
        self.coordinateTransforms = coordinateTransforms
    }

    private var isActive: Bool {
        coordinateTransforms.session.state != .initial
    }

    var body: some View {
        RealityView { content in
            rootEntity.isEnabled = isActive

            let session = SpatialTrackingSession()
            let configuration = SpatialTrackingSession.Configuration(tracking: [.hand])
            let unapprovedCapabilities = await session.run(configuration)
            if let unapprovedCapabilities, unapprovedCapabilities.anchor.contains(.hand) {
                print("User has rejected hand data for your app.")
            } else {
                print("start tracking hand data.")
                indexFingerTipAnchor = AnchorEntity(.hand(AnchoringComponent.Target.Chirality.right, location: .indexFingerTip), trackingMode: .continuous)
                indexFingerTipAnchor.addChild(rightFingerEntity)
                rootEntity.addChild(indexFingerTipAnchor)
            }
            rootEntity.addChild(indexFingerTipGuideBall)
            content.add(rootEntity)
        }
        .onChange(of: coordinateTransforms.session.state) { _, newState in
            rootEntity.isEnabled = newState != .initial
        }
        .onChange(of: coordinateTransforms.session.requestedTransform) {
            if coordinateTransforms.session.requestedTransform {
                fingerSignal(flag: true)
                Task { @MainActor in
                    // 指を合わせる猶予の後、静止している間のサンプルを平均して位置を決める
                    try? await Task.sleep(for: Self.positioningDelay)
                    let fingerTipPosition = await captureStableFingerTipPosition()
                    fingerSignal(flag: false)
                    let latestRightIndexFingerCoordinates: simd_float4x4 = .init(pos: fingerTipPosition)
                    let setTransformRPCResult = rpcModel.run(
                        sync: CoordinateTransformEntity.request(
                            .setTransform(
                                .init(
                                    peerId: rpcModel.mcPeerIDUUIDWrapper.mine.hash,
                                    matrix: latestRightIndexFingerCoordinates
                                )
                            ),
                            to: coordinateTransforms.session.otherPeerId
                        )
                    )
                    print("座標変換行列を送信: peerId=\(rpcModel.mcPeerIDUUIDWrapper.mine.hash), matrix=\(latestRightIndexFingerCoordinates)")
                    if case .failure(let e) = setTransformRPCResult {
                        print("Failed to set transform: \(e)")
                    }
                }
            }
        }
        .onChange(of: coordinateTransforms.session.matrixCount) {
            if coordinateTransforms.session.matrixCount == 0 {
                return
            }

            guard coordinateTransforms.session.state == .getTransformMatrixHost else {
                return
            }

            guard let nextPos: SIMD3<Float> = coordinateTransforms.getNextIndexFingerTipPosition()
            else {
                print("No next index finger tip position available.")
                return
            }
            enableIndexFingerTipGuideBall(position: nextPos)
        }
        .onChange(of: coordinateTransforms.affineMatrixs) {
            disableIndexFingerTipGuideBall()
        }
    }

    /// 指先を目標位置へ合わせるための猶予
    private static let positioningDelay: Duration = .seconds(2)
    /// 1 回の計測でサンプルを集める時間
    private static let samplingDuration: Duration = .seconds(1)
    /// サンプルを取る間隔（約 90Hz）
    private static let samplingInterval: Duration = .milliseconds(11)
    /// 手が動いていて計測をやり直す最大回数
    private static let maxSamplingAttempts = 3

    /// 右手人差し指の位置を一定時間サンプリングし、外れ値を除いた平均を返す。
    /// 手が動いていた場合は計測し直し、最後まで安定しなければ最もばらつきの小さい結果を使う。
    @MainActor
    private func captureStableFingerTipPosition() async -> SIMD3<Float> {
        var best: PositionEstimate?
        for _ in 0..<Self.maxSamplingAttempts {
            var samples: [SIMD3<Float>] = []
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: Self.samplingDuration)
            while clock.now < deadline {
                samples.append(rightFingerEntity.position(relativeTo: nil))
                try? await Task.sleep(for: Self.samplingInterval)
            }
            guard let estimate = robustMeanPosition(of: samples) else { continue }
            if best == nil || estimate.standardDeviation < best!.standardDeviation {
                best = estimate
            }
            if estimate.isStable() { break }
        }
        return best?.position ?? rightFingerEntity.position(relativeTo: nil)
    }

    private func fingerSignal(flag: Bool) {
        if flag {
            let goldColor = UIColor(red: 255 / 255, green: 215 / 255, blue: 0 / 255, alpha: 1.0)
            let material = SimpleMaterial(color: goldColor, isMetallic: true)
            self.rightFingerEntity.model?.materials = [material]
        } else {
            let silverColor = UIColor(red: 220 / 255, green: 220 / 255, blue: 220 / 255, alpha: 1.0)
            let material = SimpleMaterial(color: silverColor, isMetallic: true)
            self.rightFingerEntity.model?.materials = [material]
        }
    }

    private func enableIndexFingerTipGuideBall(position: SIMD3<Float>) {
        indexFingerTipGuideBall.setPosition(position, relativeTo: nil)
        indexFingerTipGuideBall.isEnabled = true
    }

    private func disableIndexFingerTipGuideBall() {
        indexFingerTipGuideBall.isEnabled = false
    }
}

#Preview {
    let send = ExchangeDataWrapper()
    let receive = ExchangeDataWrapper()
    let peers = MCPeerIDUUIDWrapper()
    let coordinateTransforms = CoordinateTransforms()

    TransformationMatrixPreparationImmersiveView(
        rpcModel: RPCModel(
            sendExchangeDataWrapper: send,
            receiveExchangeDataWrapper: receive,
            mcPeerIDUUIDWrapper: peers,
            entities: [
                RPCEntityRegistration<CoordinateTransformEntity>(handler: coordinateTransforms)
            ]
        ),
        coordinateTransforms: coordinateTransforms
    )
}
