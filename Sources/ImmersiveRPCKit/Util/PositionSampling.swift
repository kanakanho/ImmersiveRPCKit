//
//  PositionSampling.swift
//  ImmersiveRPCKit
//
//  Created by kanakanho on 2026/10/23.
//

import simd

/// 複数フレームの位置サンプルから求めた代表位置
struct PositionEstimate {
    /// 外れ値を除いたサンプルの平均位置
    var position: SIMD3<Float>
    /// 外れ値を除いたサンプルの標準偏差 (m)
    var standardDeviation: Float
    /// 平均に使ったサンプル数
    var usedCount: Int
    /// 入力したサンプル数
    var totalCount: Int

    /// 手が静止していたとみなせるか
    func isStable(maxStandardDeviation: Float = 0.005, minUsedRatio: Float = 0.7) -> Bool {
        standardDeviation <= maxStandardDeviation
            && Float(usedCount) >= minUsedRatio * Float(totalCount)
    }
}

private func median(_ values: [Float]) -> Float {
    let sorted = values.sorted()
    let mid = sorted.count / 2
    return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
}

/// 位置サンプルの成分ごとの中央値から `outlierDistance` 以上離れたものを外れ値として除き、残りの平均を求める。
///
/// - Parameters:
///   - samples: 位置サンプル
///   - outlierDistance: 中央値からこの距離 (m) を超えるサンプルを外れ値とする
/// - Returns: 代表位置。`samples` が空のときは `nil`
func robustMeanPosition(of samples: [SIMD3<Float>], outlierDistance: Float = 0.01) -> PositionEstimate? {
    guard !samples.isEmpty else { return nil }

    let center = SIMD3<Float>(
        median(samples.map(\.x)),
        median(samples.map(\.y)),
        median(samples.map(\.z))
    )
    let inliers = samples.filter { simd_distance($0, center) <= outlierDistance }
    // サンプルが大きく散らばっていると全て外れ値になる。その場合は不安定として中央値を返す
    guard !inliers.isEmpty else {
        return PositionEstimate(position: center, standardDeviation: 0, usedCount: 0, totalCount: samples.count)
    }

    let mean = inliers.reduce(.zero, +) / Float(inliers.count)
    let variance = inliers.reduce(0) { $0 + simd_distance_squared($1, mean) } / Float(inliers.count)
    return PositionEstimate(
        position: mean,
        standardDeviation: variance.squareRoot(),
        usedCount: inliers.count,
        totalCount: samples.count
    )
}
