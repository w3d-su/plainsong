import AppKit
@testable import EditorKit
import QuartzCore
import XCTest

@MainActor
final class PrismGlassBackdropViewTests: XCTestCase {
    func testLightsMoveThroughRepeatingWindowServerAnimations() throws {
        let tree = PrismGlassBackdropView().tree
        XCTAssertTrue(tree.hasAnimations)
        for (layer, orb) in zip(tree.orbLayers, tree.motion.orbs) {
            let drift = try XCTUnwrap(layer.animation(forKey: PrismGlassLayerTree.driftKey) as? CAKeyframeAnimation)
            XCTAssertEqual(drift.keyPath, "anchorPoint")
            XCTAssertEqual(drift.values?.count, orb.drift.count)
            XCTAssertEqual(drift.duration, orb.driftDuration)
            assertRepeatsGently(drift)
            let breathe = try XCTUnwrap(layer.animation(forKey: PrismGlassLayerTree.breatheKey) as? CABasicAnimation)
            XCTAssertEqual(breathe.keyPath, "opacity")
            XCTAssertEqual(breathe.duration, orb.breatheDuration)
            assertRepeatsGently(breathe)
        }
        for layer in [tree.arcHalation, tree.arcSpectrum] {
            for key in [PrismGlassLayerTree.driftKey, PrismGlassLayerTree.breatheKey, PrismGlassLayerTree.swellKey] {
                let animation = try XCTUnwrap(layer.animation(forKey: key), key)
                assertRepeatsGently(animation)
            }
        }
    }

    /// "Not eye-catching": small, slow, unsynchronized movement at a low frame rate.
    func testStandardMotionStaysSubtle() {
        let motion = PrismGlassMotion.standard
        XCTAssertEqual(motion.orbs.count, PrismGlassPalette.dark.orbs.count)
        XCTAssertEqual(motion.orbs.count, PrismGlassPalette.light.orbs.count)
        for orb in motion.orbs {
            for offset in orb.drift {
                XCTAssertLessThanOrEqual(max(abs(offset.dx), abs(offset.dy)), 0.08)
            }
            XCTAssertGreaterThanOrEqual(orb.driftDuration, 20)
            XCTAssertGreaterThanOrEqual(orb.breatheDuration, 8)
            XCTAssertGreaterThanOrEqual(orb.breathe.lowerBound, 0.6)
            XCTAssertLessThanOrEqual(orb.breathe.upperBound, 1)
        }
        XCTAssertEqual(Set(motion.orbs.map(\.driftDuration)).count, motion.orbs.count)
        XCTAssertEqual(Set(motion.orbs.map(\.breatheDuration)).count, motion.orbs.count)
        let arc = motion.arc
        XCTAssertGreaterThanOrEqual(arc.driftDuration, 20)
        XCTAssertGreaterThanOrEqual(arc.swellDuration, 8)
        XCTAssertGreaterThanOrEqual(arc.swell.lowerBound, 0.95)
        XCTAssertLessThanOrEqual(arc.swell.upperBound, 1.05)
        for offset in arc.drift {
            XCTAssertLessThanOrEqual(max(abs(offset.dx), abs(offset.dy)), 0.05)
        }
        // Every frame recomposites the whole window; this light needs no more than 12.
        XCTAssertLessThanOrEqual(motion.maximumFrameRate, 12)
        XCTAssertLessThanOrEqual(motion.minimumFrameRate, motion.preferredFrameRate)
        XCTAssertLessThanOrEqual(motion.preferredFrameRate, motion.maximumFrameRate)
    }

    func testReduceMotionShowsAStillFrame() {
        let view = PrismGlassBackdropView(style: .init(animates: false))
        XCTAssertFalse(view.tree.hasAnimations)
        XCTAssertFalse(view.isMoving)
        for layer in view.tree.orbLayers + [view.tree.arcHalation, view.tree.arcSpectrum] {
            XCTAssertNil(layer.animationKeys())
        }
        XCTAssertFalse(view.tree.lights.isHidden)
    }

    func testReduceTransparencyMakesTheGlassSolid() throws {
        let view = PrismGlassBackdropView()
        view.style = .init(animates: true, isOpaque: true)
        let tree = view.tree
        XCTAssertTrue(tree.isOpaque)
        XCTAssertFalse(tree.hasAnimations)
        XCTAssertTrue(tree.lights.isHidden)
        XCTAssertEqual(tree.grainGrid.opacity, 0)
        XCTAssertEqual(try XCTUnwrap(tree.veil.backgroundColor).alpha, 1)

        view.style = .init()
        XCTAssertFalse(tree.isOpaque)
        XCTAssertTrue(tree.hasAnimations)
        XCTAssertFalse(tree.lights.isHidden)
        XCTAssertEqual(tree.grainGrid.opacity, Float(tree.palette.grainOpacity))
        XCTAssertEqual(try XCTUnwrap(tree.veil.backgroundColor).alpha, tree.palette.veil.alpha, accuracy: 0.001)
    }

    func testPauseFreezesAndResumeContinues() {
        let tree = PrismGlassLayerTree(palette: .dark)
        tree.setAnimated(true)
        tree.setPaused(true)
        XCTAssertTrue(tree.isPaused)
        XCTAssertEqual(tree.root.speed, 0)
        let frozenAt = tree.root.timeOffset
        XCTAssertGreaterThan(frozenAt, 0)

        tree.setPaused(false)
        XCTAssertFalse(tree.isPaused)
        XCTAssertEqual(tree.root.speed, 1)
        XCTAssertEqual(tree.root.timeOffset, 0)
        // Local time resumes where it froze instead of jumping by the time spent paused.
        XCTAssertEqual(tree.root.convertTime(CACurrentMediaTime(), from: nil), frozenAt, accuracy: 0.5)
    }

    func testLightsMoveOnlyWhileTheAppIsActiveAndTheWindowVisible() {
        XCTAssertTrue(PrismGlassBackdropView.shouldMove(appIsActive: true, windowIsVisible: true))
        XCTAssertFalse(PrismGlassBackdropView.shouldMove(appIsActive: false, windowIsVisible: true))
        XCTAssertFalse(PrismGlassBackdropView.shouldMove(appIsActive: true, windowIsVisible: false))
        XCTAssertFalse(PrismGlassBackdropView.shouldMove(appIsActive: false, windowIsVisible: false))

        let detached = PrismGlassBackdropView()
        XCTAssertTrue(detached.tree.hasAnimations)
        XCTAssertFalse(detached.isMoving, "a view outside a window holds its frame")

        detached.keepsMovingForTesting = true
        XCTAssertTrue(detached.isMoving)
        detached.keepsMovingForTesting = false
        XCTAssertFalse(detached.isMoving)
    }

    func testTakesNoClicksAndStaysOutOfAccessibility() {
        let view = PrismGlassBackdropView()
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        XCTAssertNil(view.hitTest(NSPoint(x: 150, y: 100)))
        XCTAssertFalse(view.isAccessibilityElement())
    }

    func testAppearanceSelectsThePalette() {
        let view = PrismGlassBackdropView()
        view.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(view.paletteVariant, .dark)
        XCTAssertEqual(view.tree.palette, .dark)
        view.appearance = NSAppearance(named: .aqua)
        XCTAssertEqual(view.paletteVariant, .light)
        XCTAssertEqual(view.tree.base.colors?.count, 2)
    }

    func testLayoutScalesTheLightAndTilesTheGrain() {
        let view = PrismGlassBackdropView()
        view.setFrameSize(NSSize(width: 900, height: 600))
        let tree = view.tree
        for (layer, orb) in zip(tree.orbLayers, tree.motion.orbs) {
            XCTAssertEqual(layer.bounds.width, CGFloat(900 * orb.diameter), accuracy: 0.001)
            XCTAssertEqual(layer.bounds.width, layer.bounds.height)
        }
        XCTAssertEqual(tree.arcSpectrum.bounds.width, CGFloat(900 * tree.motion.arc.radius * 2), accuracy: 0.001)
        for layer in [tree.base, tree.lights, tree.veil, tree.sheen, tree.grainGrid] as [CALayer] {
            XCTAssertEqual(layer.frame, CGRect(x: 0, y: 0, width: 900, height: 600))
        }
        let tile = CGFloat(PrismGlassGrain.tileSize)
        XCTAssertGreaterThanOrEqual(CGFloat(tree.grainRow.instanceCount) * tile, 900)
        XCTAssertGreaterThanOrEqual(CGFloat(tree.grainGrid.instanceCount) * tile, 600)
        XCTAssertLessThan(CGFloat(tree.grainRow.instanceCount - 1) * tile, 900)
    }

    private func assertRepeatsGently(
        _ animation: CAAnimation,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(animation.repeatCount, .infinity, file: file, line: line)
        XCTAssertTrue(animation.autoreverses, file: file, line: line)
        XCTAssertFalse(animation.isRemovedOnCompletion, file: file, line: line)
        XCTAssertGreaterThanOrEqual(animation.duration, 8, file: file, line: line)
        let rates = animation.preferredFrameRateRange
        XCTAssertLessThanOrEqual(rates.maximum, 12, file: file, line: line)
        XCTAssertLessThanOrEqual(rates.preferred ?? rates.maximum, rates.maximum, file: file, line: line)
    }
}
