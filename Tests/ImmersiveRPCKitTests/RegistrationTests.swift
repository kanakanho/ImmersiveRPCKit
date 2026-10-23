//
//  RegistrationTests.swift
//  ImmersiveRPCKit
//
//  指合わせによる座標変換の計算（剛体変換の推定・サンプル平均・残差チェック）のテスト
//

import Foundation
import Testing
import simd

@testable import ImmersiveRPCKit

// MARK: - テスト用データ

/// 再現性のある乱数（SplitMix64）
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 平均 0・標準偏差 `sigma` の正規乱数（Box-Muller 法）
private func gaussian(_ sigma: Double, using rng: inout SeededGenerator) -> Double {
    let u1 = Double.random(in: 1e-9..<1, using: &rng)
    let u2 = Double.random(in: 0..<1, using: &rng)
    return sigma * (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
}

/// 指先の目安位置（`CoordinateTransforms.guideOffsets`）に沿った 6 点
private let guidePoints: [SIMD3<Double>] =
    [SIMD3<Double>.zero] + CoordinateTransforms.guideOffsets.map { SIMD3<Double>($0) }

private let trueRotation = simd_double3x3(simd_quatd(angle: 0.7, axis: simd_normalize(SIMD3<Double>(0.3, 1, -0.2))))
private let trueTranslation = SIMD3<Double>(1.2, -0.4, 2.5)

private func applyTrueTransform(_ p: SIMD3<Double>) -> SIMD3<Double> {
    trueRotation * p + trueTranslation
}

private func apply(_ m: simd_double4x4, to p: SIMD3<Double>) -> SIMD3<Double> {
    let v = m * SIMD4<Double>(p, 1)
    return SIMD3<Double>(v.x, v.y, v.z)
}

private func apply(_ m: simd_float4x4, to p: SIMD3<Float>) -> SIMD3<Float> {
    let v = m * SIMD4<Float>(p, 1)
    return SIMD3<Float>(v.x, v.y, v.z)
}

// MARK: - 剛体変換の推定

@Suite struct RigidTransformTests {

    @Test func recoversRotationAndTranslationExactly() throws {
        let to = guidePoints.map(applyTrueTransform)

        let estimate = try #require(calcRigidTransform(from: guidePoints, to: to))

        #expect(estimate.quality.rmse < 1e-9)
        #expect(estimate.scale == 1)
        for p in guidePoints {
            #expect(simd_distance(apply(estimate.matrix, to: p), applyTrueTransform(p)) < 1e-9)
        }
        // 列ベクトル規約: 並進は columns.3、回転部分の行列式は +1
        #expect(simd_distance(SIMD3<Double>(estimate.matrix.columns.3.x, estimate.matrix.columns.3.y, estimate.matrix.columns.3.z), trueTranslation) < 1e-9)
        let rotation = simd_double3x3(
            SIMD3<Double>(estimate.matrix.columns.0.x, estimate.matrix.columns.0.y, estimate.matrix.columns.0.z),
            SIMD3<Double>(estimate.matrix.columns.1.x, estimate.matrix.columns.1.y, estimate.matrix.columns.1.z),
            SIMD3<Double>(estimate.matrix.columns.2.x, estimate.matrix.columns.2.y, estimate.matrix.columns.2.z)
        )
        #expect(abs(simd_determinant(rotation) - 1) < 1e-9)
    }

    @Test func worksWithThreeNonCollinearPoints() throws {
        let from = Array(guidePoints[0..<3])
        let estimate = try #require(calcRigidTransform(from: from, to: from.map(applyTrueTransform)))

        #expect(estimate.quality.rmse < 1e-9)
        // 使っていない点も正しく写せる
        let unused = guidePoints[5]
        #expect(simd_distance(apply(estimate.matrix, to: unused), applyTrueTransform(unused)) < 1e-9)
    }

    @Test func returnsNilForCollinearPoints() {
        let line: [SIMD3<Double>] = [[0, 0, 0], [1, 0, 0], [2, 0, 0], [3, 0, 0]]
        #expect(calcRigidTransform(from: line, to: line.map(applyTrueTransform)) == nil)
    }

    @Test func returnsNilForTooFewOrMismatchedPoints() {
        let two = Array(guidePoints[0..<2])
        #expect(calcRigidTransform(from: two, to: two) == nil)
        #expect(calcRigidTransform(from: guidePoints, to: Array(guidePoints[0..<4])) == nil)
    }

    @Test func neverReturnsReflection() throws {
        // 鏡映した点群でも det = +1 の回転で最良近似を返す
        let mirrored = guidePoints.map { SIMD3<Double>(-$0.x, $0.y, $0.z) }
        let estimate = try #require(calcRigidTransform(from: guidePoints, to: mirrored))
        let rotation = simd_double3x3(
            SIMD3<Double>(estimate.matrix.columns.0.x, estimate.matrix.columns.0.y, estimate.matrix.columns.0.z),
            SIMD3<Double>(estimate.matrix.columns.1.x, estimate.matrix.columns.1.y, estimate.matrix.columns.1.z),
            SIMD3<Double>(estimate.matrix.columns.2.x, estimate.matrix.columns.2.y, estimate.matrix.columns.2.z)
        )
        #expect(abs(simd_determinant(rotation) - 1) < 1e-9)
        #expect(estimate.quality.rmse > 0)
    }

    @Test func estimatesUniformScaleOnlyWhenRequested() throws {
        let to = guidePoints.map { 1.5 * applyTrueTransform($0) }

        let withScale = try #require(calcRigidTransform(from: guidePoints, to: to, estimateScale: true))
        #expect(abs(withScale.scale - 1.5) < 1e-9)
        #expect(withScale.quality.rmse < 1e-9)

        let rigid = try #require(calcRigidTransform(from: guidePoints, to: to))
        #expect(rigid.scale == 1)
        #expect(rigid.quality.rmse > 1e-3)
    }

    @Test func averagesOutNoiseWithRedundantPoints() throws {
        var rng = SeededGenerator(state: 42)
        let sigma = 0.005
        let probe = SIMD3<Double>(0.5, 0.5, 0.5)

        func meanProbeError(points: [SIMD3<Double>]) throws -> Double {
            var total = 0.0
            let trials = 200
            for _ in 0..<trials {
                let noisy = points.map {
                    applyTrueTransform($0) + SIMD3<Double>(gaussian(sigma, using: &rng), gaussian(sigma, using: &rng), gaussian(sigma, using: &rng))
                }
                let estimate = try #require(calcRigidTransform(from: points, to: noisy))
                total += simd_distance(apply(estimate.matrix, to: probe), applyTrueTransform(probe))
            }
            return total / Double(trials)
        }

        let fourPoints = try meanProbeError(points: Array(guidePoints[0..<4]))
        let sixPoints = try meanProbeError(points: guidePoints)

        // σ = 5mm のノイズでも誤差は 2cm 未満に収まり、点数を増やすと小さくなる
        #expect(fourPoints < 0.02)
        #expect(sixPoints < fourPoints)
    }

    @Test func robustVariantExcludesSingleOutlier() throws {
        var to = guidePoints.map(applyTrueTransform)
        to[3] += SIMD3<Double>(0.08, 0, 0)

        let plain = try #require(calcRigidTransform(from: guidePoints, to: to))
        #expect(plain.quality.rmse > 0.01)

        let robust = try #require(calcRobustRigidTransform(from: guidePoints, to: to, rmseTolerance: 0.01))
        #expect(robust.quality.excludedIndices == [3])
        #expect(robust.quality.rmse < 1e-9)
        // 除外した点の残差は全点の残差として残る
        #expect(robust.quality.residuals.count == guidePoints.count)
        #expect(abs(robust.quality.residuals[3] - 0.08) < 1e-9)
    }

    @Test func robustVariantKeepsAllPointsWithinTolerance() throws {
        let to = guidePoints.map(applyTrueTransform)
        let robust = try #require(calcRobustRigidTransform(from: guidePoints, to: to, rmseTolerance: 0.01))
        #expect(robust.quality.excludedIndices.isEmpty)
    }

    @Test func robustVariantDoesNotExcludeBelowMinimumPoints() throws {
        var to = Array(guidePoints[0..<4]).map(applyTrueTransform)
        to[3] += SIMD3<Double>(0.08, 0, 0)

        let robust = try #require(
            calcRobustRigidTransform(from: Array(guidePoints[0..<4]), to: to, rmseTolerance: 0.01))
        #expect(robust.quality.excludedIndices.isEmpty)
        #expect(robust.quality.rmse > 0.01)
    }
}

// MARK: - 位置サンプルの平均

@Suite struct PositionSamplingTests {

    @Test func returnsNilForNoSamples() {
        #expect(robustMeanPosition(of: []) == nil)
    }

    @Test func averagesStableSamples() throws {
        let samples: [SIMD3<Float>] = [[1.000, 2, 3], [1.002, 2, 3], [0.998, 2, 3]]
        let estimate = try #require(robustMeanPosition(of: samples))

        #expect(simd_distance(estimate.position, [1, 2, 3]) < 1e-5)
        #expect(estimate.usedCount == 3)
        #expect(estimate.isStable())
    }

    @Test func rejectsOutlierSamples() throws {
        var samples = [SIMD3<Float>](repeating: [1, 2, 3], count: 9)
        samples.append([1.5, 2, 3])  // 追跡が飛んだフレーム
        let estimate = try #require(robustMeanPosition(of: samples))

        #expect(simd_distance(estimate.position, [1, 2, 3]) < 1e-5)
        #expect(estimate.usedCount == 9)
        #expect(estimate.totalCount == 10)
        #expect(estimate.isStable())
    }

    @Test func movingHandIsNotStable() throws {
        // 1 秒間に 3cm 動いた手
        let samples = (0..<90).map { SIMD3<Float>(Float($0) * 0.03 / 90, 0, 0) }
        let estimate = try #require(robustMeanPosition(of: samples))

        #expect(!estimate.isStable())
    }
}

// MARK: - CoordinateTransforms の計算

@Suite struct CoordinateTransformsRegistrationTests {

    /// 指先の位置 `points`（A 側）と、それを真の変換で写した位置（B 側）を登録して confirm 状態にする
    private func makeConfirmedTransforms(
        bPoints: [SIMD3<Double>]? = nil
    ) -> CoordinateTransforms {
        let transforms = CoordinateTransforms()
        _ = transforms.initMyPeer(param: .init(peerId: .test(100)))
        _ = transforms.initOtherPeer(param: .init(peerId: .test(200)))
        let b = bPoints ?? guidePoints.map(applyTrueTransform)
        for p in guidePoints {
            _ = transforms.setTransform(param: .init(peerId: .test(200), matrix: simd_float4x4(pos: SIMD3<Float>(p))))
        }
        for p in b {
            _ = transforms.setTransform(param: .init(peerId: .test(100), matrix: simd_float4x4(pos: SIMD3<Float>(p))))
        }
        return transforms
    }

    @Test func defaultLimitIsSixPoints() {
        #expect(CoordinateTransforms().session.matrixCountLimit == 6)
        #expect(CoordinateTransforms.guideOffsets.count == CoordinateTransforms().session.matrixCountLimit - 1)
    }

    @Test func guidePointsAreNotCoplanar() {
        // 基準点から見た 3 つの目安位置が作る平行六面体の体積が 0 でなければ、全体は 1 つの平面に収まらない
        let o = CoordinateTransforms.guideOffsets
        let volume = abs(simd_dot(SIMD3<Double>(o[0]), simd_cross(SIMD3<Double>(o[1]), SIMD3<Double>(o[2]))))
        #expect(volume > 1e-3)
        #expect(Set(guidePoints.map { [$0.x, $0.y, $0.z] }).count == guidePoints.count)
    }

    @Test func clacAffineMatrixMapsHostPointsToClientPoints() throws {
        let transforms = makeConfirmedTransforms()
        #expect(transforms.session.state == .confirm)

        let result = transforms.clacAffineMatrix()

        #expect(result.success)
        let quality = try #require(transforms.session.registrationQuality)
        #expect(quality.rmse < 1e-4)
        for p in guidePoints {
            let mapped = apply(transforms.session.affineMatrixAtoB, to: SIMD3<Float>(p))
            let expected = SIMD3<Float>(applyTrueTransform(p))
            #expect(simd_distance(mapped, expected) < 1e-4)
        }
        // 逆方向も整合する
        let roundTrip = transforms.session.affineMatrixBtoA * transforms.session.affineMatrixAtoB
        #expect(simd_almost_equal_elements(roundTrip, matrix_identity_float4x4, 1e-4))
    }

    @Test func clacAffineMatrixRejectsLargeResidual() {
        // 全ての点を別々の方向に 4cm ずらして、剛体変換では説明できないずれを作る
        let offsets: [SIMD3<Double>] = [
            [0.04, 0, 0], [-0.04, 0, 0], [0, 0.04, 0], [0, -0.04, 0], [0, 0, 0.04], [0, 0, -0.04],
        ]
        let b = zip(guidePoints, offsets).map { applyTrueTransform($0) + $1 }
        let transforms = makeConfirmedTransforms(bPoints: b)

        let result = transforms.clacAffineMatrix()

        #expect(!result.success)
        #expect(result.errorMessage.contains("ずれが大きすぎます"))
        #expect(transforms.session.affineMatrixAtoB == .init())
        #expect((transforms.session.registrationQuality?.rmse ?? 0) > transforms.session.rmseTolerance)
    }

    @Test func clacAffineMatrixDropsOutlierPointWhenPossible() throws {
        var b = guidePoints.map(applyTrueTransform)
        b[4] += SIMD3<Double>(0, 0.1, 0)  // 1 点だけ指を置き間違えた
        let transforms = makeConfirmedTransforms(bPoints: b)

        let result = transforms.clacAffineMatrix()

        #expect(result.success)
        let quality = try #require(transforms.session.registrationQuality)
        #expect(quality.excludedIndices == [4])
        let mapped = apply(transforms.session.affineMatrixAtoB, to: SIMD3<Float>(guidePoints[4]))
        #expect(simd_distance(mapped, SIMD3<Float>(applyTrueTransform(guidePoints[4]))) < 1e-4)
    }

    @Test func clacAffineMatrixFailsOutsideConfirmState() {
        let transforms = CoordinateTransforms()
        #expect(!transforms.clacAffineMatrix().success)
    }

    @Test func nextFingerTipPositionFollowsGuideOffsets() throws {
        let transforms = CoordinateTransforms()
        _ = transforms.initMyPeer(param: .init(peerId: .test(200)))
        _ = transforms.initOtherPeer(param: .init(peerId: .test(100)))
        let first = SIMD3<Float>(0.1, 1.2, -0.5)
        _ = transforms.setTransform(param: .init(peerId: .test(200), matrix: simd_float4x4(pos: first)))

        for (index, offset) in CoordinateTransforms.guideOffsets.enumerated() {
            transforms.session.matrixCount = index + 1
            let next = try #require(transforms.getNextIndexFingerTipPosition())
            #expect(simd_distance(next, first + offset) < 1e-6)
        }
    }
}
