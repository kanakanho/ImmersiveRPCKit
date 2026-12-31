//
//  SharedSpaceRoot.swift
//  ImmersiveRPCKit
//

import Observation
import RealityKit
import SwiftUI

/// 共有空間の原点を RealityKit のエンティティとして表示する部品
///
/// 状態は `CoordinateTransforms` が持ち、このクラスはそれとエンティティの位置を同期するだけです。
/// - `sharedToDisplay` が変わると、`entity` の位置を合わせる
///   （指合わせ済みなら共有空間が現実空間に重なる位置、リモートなら `placement`）
/// - リモートでユーザーがハンドルをつまんで動かすと、`setPlacement(_:)` で書き戻す
///
/// 共有するオブジェクトはすべて `entity` の子にし、位置は共有空間の座標（`entity` を基準にした座標）で扱います。
/// RPC で受け取った座標はそのまま子の位置に使え、同じコードのまま現地でもリモートでも動きます。
///
/// ```swift
/// let sharedRoot = SharedSpaceRoot(coordinateTransforms: coordinateTransforms)
///
/// RealityView { content in
///     sharedRoot.install(in: &content)
///     sharedRoot.entity.addChild(myObject)
/// }
/// ```
///
/// このクラスを使わずに自分で表示する場合は、`coordinateTransforms.sharedToDisplay` を読んで反映し、
/// 動かすときは `coordinateTransforms.setPlacement(_:)` を呼んでください。
@available(visionOS 26.0, *)
@MainActor
@Observable
public final class SharedSpaceRoot {
    /// リモート時に共有空間を動かすためのハンドル
    public enum Handle {
        /// 足元に半透明の円盤を表示する
        case standard(radius: Float = 0.15)
        /// 自分で用意したエンティティをハンドルにする（`collisionShapes` は `entity` から見た位置）
        case custom(Entity, collisionShapes: [ShapeResource])
        /// ハンドルを付けない（`setPlacement(_:)` を呼んで動かす）
        case none
    }

    /// 共有空間の原点
    public let entity: Entity
    /// 今ハンドルで動かせる状態か
    public private(set) var isMovable = false

    @ObservationIgnored public let coordinateTransforms: CoordinateTransforms
    @ObservationIgnored private let handleEntity: Entity?
    @ObservationIgnored private let collisionShapes: [ShapeResource]
    @ObservationIgnored private var subscriptions: [EventSubscription] = []
    /// ハンドルの操作中は、`sharedToDisplay` からエンティティへの反映を止める（操作と取り合わないため）
    @ObservationIgnored private(set) var isManipulating = false

    public init(coordinateTransforms: CoordinateTransforms, handle: Handle = .standard()) {
        self.coordinateTransforms = coordinateTransforms
        entity = Entity()
        entity.name = "SharedSpaceRoot"

        switch handle {
        case .standard(let radius):
            let disc = ModelEntity(
                mesh: .generateCylinder(height: 0.01, radius: radius),
                materials: [SimpleMaterial(color: UIColor.white.withAlphaComponent(0.35), isMetallic: false)]
            )
            disc.name = "SharedSpaceRootHandle"
            handleEntity = disc
            collisionShapes = [.generateBox(width: radius * 2, height: 0.02, depth: radius * 2)]
        case .custom(let custom, let shapes):
            handleEntity = custom
            collisionShapes = shapes
        case .none:
            handleEntity = nil
            collisionShapes = []
        }
        if let handleEntity {
            handleEntity.isEnabled = false
            entity.addChild(handleEntity)
        }

        observeCoordinateTransforms()
    }

    /// `entity` を RealityView に追加し、ハンドルの操作を `placement` に書き戻せるようにする
    public func install(in content: inout RealityViewContent) {
        content.add(entity)
        subscriptions = [
            content.subscribe(to: ManipulationEvents.WillBegin.self, on: entity) { [weak self] _ in
                self?.isManipulating = true
            },
            content.subscribe(to: ManipulationEvents.DidUpdateTransform.self, on: entity) { [weak self] _ in
                self?.writeBackEntityTransform()
            },
            content.subscribe(to: ManipulationEvents.WillEnd.self, on: entity) { [weak self] _ in
                guard let self else { return }
                self.isManipulating = false
                self.writeBackEntityTransform()
            },
        ]
    }

    // MARK: - 同期

    /// 監視を同期的に登録してから現在の状態を反映する（登録前の変化を取りこぼさないため）
    private func observeCoordinateTransforms() {
        let (sharedToDisplay, canMove) = withObservationTracking {
            (coordinateTransforms.sharedToDisplay, coordinateTransforms.canMovePlacement)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeCoordinateTransforms() }
        }
        setMovable(canMove && handleEntity != nil)
        if !isManipulating, entity.transform.matrix != sharedToDisplay {
            entity.transform = Transform(matrix: sharedToDisplay)
        }
    }

    /// ハンドルで動かしたエンティティの位置を `placement` に書き戻す
    ///
    /// 動かせるのはリモート（`toShared` が単位行列）の間だけなので、エンティティの位置がそのまま `placement` になります。
    func writeBackEntityTransform() {
        let matrix = entity.transform.matrix
        guard matrix != coordinateTransforms.sharedToDisplay else { return }
        coordinateTransforms.setPlacement(matrix * coordinateTransforms.mySharedSpace.toShared)
    }

    private func setMovable(_ movable: Bool) {
        guard movable != isMovable else { return }
        isMovable = movable
        handleEntity?.isEnabled = movable
        if movable {
            ManipulationComponent.configureEntity(entity, collisionShapes: collisionShapes)
            var manipulation = entity.components[ManipulationComponent.self] ?? ManipulationComponent()
            // 手を離した位置にとどまる
            manipulation.releaseBehavior = .stay
            entity.components.set(manipulation)
        } else {
            isManipulating = false
            entity.components.remove(ManipulationComponent.self)
            entity.components.remove(InputTargetComponent.self)
            entity.components.remove(CollisionComponent.self)
            entity.components.remove(HoverEffectComponent.self)
        }
    }
}
