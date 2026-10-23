//
//  RigidTransform.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/10/23.
//

import Accelerate
import simd

// MARK: - 推定結果

/// 点群の位置合わせ（剛体変換）の品質
public struct RegistrationQuality: Sendable, Equatable {
    /// 推定に使った点の残差の二乗平均平方根 (m)
    public var rmse: Double
    /// 推定に使った点の残差の最大値 (m)
    public var maxResidual: Double
    /// すべての対応点の残差 (m)。除外した点も含む
    public var residuals: [Double]
    /// 外れ値として推定から除外した点の添字
    public var excludedIndices: [Int]
}

/// 位置合わせの推定結果
struct RegistrationEstimate {
    /// A 座標を B 座標へ写す 4x4 行列（列ベクトル規約: `B = matrix * A`）
    var matrix: simd_double4x4
    /// 一様スケール。`estimateScale == false` のときは 1
    var scale: Double
    var quality: RegistrationQuality
}

// MARK: - 3x3 特異値分解

/// 3x3 行列 `M = U * diag(S) * Vᵀ` を返す（LAPACK の `dgesvd`）
private func singularValueDecomposition(_ M: simd_double3x3) -> (U: simd_double3x3, S: SIMD3<Double>, V: simd_double3x3)? {
    // simd は列優先なので、そのまま LAPACK の列優先配列として渡せる
    var a: [Double] = [
        M.columns.0.x, M.columns.0.y, M.columns.0.z,
        M.columns.1.x, M.columns.1.y, M.columns.1.z,
        M.columns.2.x, M.columns.2.y, M.columns.2.z,
    ]
    var s = [Double](repeating: 0, count: 3)
    var u = [Double](repeating: 0, count: 9)
    var vt = [Double](repeating: 0, count: 9)
    var info = Int32(0)
    var lwork = Int32(-1)
    var work = [Double](repeating: 0, count: 1)

    var m = Int32(3)
    var n = Int32(3)
    var lda = m
    var ldu = m
    var ldvt = n
    var jobu: Int8 = 65  // 'A'
    var jobvt: Int8 = 65  // 'A'

    dgesvd_(&jobu, &jobvt, &m, &n, &a, &lda, &s, &u, &ldu, &vt, &ldvt, &work, &lwork, &info)
    lwork = Int32(work[0])
    work = [Double](repeating: 0, count: Int(lwork))
    dgesvd_(&jobu, &jobvt, &m, &n, &a, &lda, &s, &u, &ldu, &vt, &ldvt, &work, &lwork, &info)
    guard info == 0 else { return nil }

    // u, vt ともに列優先: 要素 (row, col) は [col * 3 + row]
    func column(_ array: [Double], _ col: Int) -> SIMD3<Double> {
        SIMD3<Double>(array[col * 3], array[col * 3 + 1], array[col * 3 + 2])
    }
    let U = simd_double3x3(columns: (column(u, 0), column(u, 1), column(u, 2)))
    // V = (Vᵀ)ᵀ なので V の列 c は Vᵀ の行 c
    func row(_ array: [Double], _ r: Int) -> SIMD3<Double> {
        SIMD3<Double>(array[r], array[3 + r], array[6 + r])
    }
    let V = simd_double3x3(columns: (row(vt, 0), row(vt, 1), row(vt, 2)))
    return (U, SIMD3<Double>(s[0], s[1], s[2]), V)
}

// MARK: - Umeyama 法

/// 対応する 2 つの点群 `from` / `to` に対し、最小二乗の意味で最もよく重なる剛体変換を求める（Umeyama 法）。
///
/// `to ≈ scale * R * from + t` を満たす回転 `R`・並進 `t`（・一様スケール）を推定する。
/// 鏡映は含まれない（`det R = +1`）。
///
/// - Parameters:
///   - from: 変換元の点群
///   - to: 変換先の点群（`from` と同じ並び順・同じ個数）
///   - estimateScale: `true` のとき一様スケールも推定する
/// - Returns: 推定結果。3 点未満、個数の不一致、または点群が一直線上（回転が一意に決まらない）の場合は `nil`
func calcRigidTransform(
    from: [SIMD3<Double>],
    to: [SIMD3<Double>],
    estimateScale: Bool = false
) -> RegistrationEstimate? {
    let count = from.count
    guard count >= 3, count == to.count else { return nil }

    let n = Double(count)
    let centroidFrom = from.reduce(.zero, +) / n
    let centroidTo = to.reduce(.zero, +) / n

    // H = Σ (a - ā)(b - b̄)ᵀ。simd の列 c は da * db[c]
    var H = simd_double3x3()
    var varianceFrom = 0.0
    for (a, b) in zip(from, to) {
        let da = a - centroidFrom
        let db = b - centroidTo
        H += simd_double3x3(columns: (da * db.x, da * db.y, da * db.z))
        varianceFrom += simd_length_squared(da)
    }

    guard varianceFrom > 0,
        let (U, S, V) = singularValueDecomposition(H),
        S.y > 1e-6 * S.x  // 一直線上の点群では回転が一意に定まらない
    else { return nil }

    // 鏡映になる場合は最小特異値の軸を反転する
    let d = simd_determinant(V * U.transpose) < 0 ? -1.0 : 1.0
    let R = V * simd_double3x3(diagonal: SIMD3<Double>(1, 1, d)) * U.transpose
    let scale = estimateScale ? (S.x + S.y + d * S.z) / varianceFrom : 1.0
    let t = centroidTo - scale * (R * centroidFrom)

    var matrix = simd_double4x4(1)
    matrix.columns.0 = SIMD4<Double>(scale * R.columns.0, 0)
    matrix.columns.1 = SIMD4<Double>(scale * R.columns.1, 0)
    matrix.columns.2 = SIMD4<Double>(scale * R.columns.2, 0)
    matrix.columns.3 = SIMD4<Double>(t, 1)

    let residuals = zip(from, to).map { simd_length(scale * (R * $0) + t - $1) }
    let rmse = (residuals.reduce(0) { $0 + $1 * $1 } / n).squareRoot()
    return RegistrationEstimate(
        matrix: matrix,
        scale: scale,
        quality: RegistrationQuality(
            rmse: rmse,
            maxResidual: residuals.max() ?? 0,
            residuals: residuals,
            excludedIndices: []
        )
    )
}

/// `calcRigidTransform` に外れ値の除外を加えた推定。
///
/// 全点での RMSE が `rmseTolerance` を超え、かつ点数に余裕がある（`minimumPoints` を超える）ときだけ、
/// 1 点ずつ除外して再推定（leave-one-out）し、RMSE が最小になる点を除く。
/// 除外しても許容値に収まらない場合は、全点での推定結果をそのまま返す（棄却するかどうかは呼び出し側が判断する）。
func calcRobustRigidTransform(
    from: [SIMD3<Double>],
    to: [SIMD3<Double>],
    rmseTolerance: Double,
    minimumPoints: Int = 4,
    estimateScale: Bool = false
) -> RegistrationEstimate? {
    guard let full = calcRigidTransform(from: from, to: to, estimateScale: estimateScale) else { return nil }
    guard full.quality.rmse > rmseTolerance, from.count > minimumPoints else { return full }

    var best: (index: Int, estimate: RegistrationEstimate)?
    for index in from.indices {
        var f = from
        var t = to
        f.remove(at: index)
        t.remove(at: index)
        guard let candidate = calcRigidTransform(from: f, to: t, estimateScale: estimateScale) else { continue }
        if best == nil || candidate.quality.rmse < best!.estimate.quality.rmse {
            best = (index, candidate)
        }
    }
    guard let (index, reduced) = best, reduced.quality.rmse <= rmseTolerance else { return full }

    // 除外した点を含めた全点の残差を、採用した変換で計算し直す
    let M = reduced.matrix
    let residuals = zip(from, to).map { (a, b) -> Double in
        let p = M * SIMD4<Double>(a, 1)
        return simd_length(SIMD3<Double>(p.x, p.y, p.z) - b)
    }
    var result = reduced
    result.quality.residuals = residuals
    result.quality.excludedIndices = [index]
    return result
}
