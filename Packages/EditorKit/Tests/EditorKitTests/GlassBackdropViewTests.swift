import AppKit
@testable import EditorKit
import QuartzCore
import XCTest

@MainActor
final class GlassBackdropViewTests: XCTestCase {
    func testLightsMoveThroughRepeatingWindowServerAnimations() throws {
        for glass in [GlassTheme.glacier, .dusk] {
            let tree = GlassBackdropView(theme: glass).tree
            XCTAssertTrue(tree.hasAnimations, "\(glass)")
            for (layer, orb) in zip(tree.orbLayers, tree.motion.orbs) {
                let drift = try XCTUnwrap(layer.animation(forKey: GlassLayerTree.driftKey) as? CAKeyframeAnimation)
                XCTAssertEqual(drift.keyPath, "anchorPoint")
                XCTAssertEqual(drift.values?.count, orb.drift.count)
                XCTAssertEqual(drift.duration, orb.driftDuration)
                assertRepeatsGently(drift)
                let breathe = try XCTUnwrap(layer.animation(forKey: GlassLayerTree.breatheKey) as? CABasicAnimation)
                XCTAssertEqual(breathe.keyPath, "opacity")
                XCTAssertEqual(breathe.duration, orb.breatheDuration)
                assertRepeatsGently(breathe)
            }
            for layer in [tree.arcHalation, tree.arcSpectrum] {
                for key in [GlassLayerTree.driftKey, GlassLayerTree.breatheKey, GlassLayerTree.swellKey] {
                    let animation = try XCTUnwrap(layer.animation(forKey: key), key)
                    assertRepeatsGently(animation)
                }
            }
        }
    }

    /// Frosted has no light, so nothing moves and the window server has nothing to animate.
    func testFrostedGlassHasNothingToMove() {
        let view = GlassBackdropView(theme: .frosted)
        view.keepsMovingForTesting = true
        XCTAssertFalse(view.tree.hasAnimations)
        XCTAssertFalse(view.isMoving)
        XCTAssertTrue(view.tree.glow.isHidden)
        for layer in view.tree.orbLayers + [view.tree.arcHalation, view.tree.arcSpectrum] {
            XCTAssertNil(layer.animationKeys())
        }

        view.theme = .glacier
        XCTAssertTrue(view.tree.hasAnimations)
        XCTAssertTrue(view.isMoving)
        XCTAssertFalse(view.tree.glow.isHidden)
        view.theme = .frosted
        XCTAssertFalse(view.tree.hasAnimations)
        XCTAssertTrue(view.tree.glow.isHidden)
    }

    /// "Not eye-catching": small, slow, unsynchronized movement at a low frame rate.
    func testStandardMotionStaysSubtle() {
        let motion = GlassMotion.standard
        for palette in GlassPalette.all {
            if let glow = palette.glow {
                XCTAssertEqual(motion.orbs.count, glow.orbs.count, "\(palette.theme) \(palette.variant)")
            }
        }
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
        let view = GlassBackdropView(theme: .dusk, style: .init(animates: false))
        XCTAssertFalse(view.tree.hasAnimations)
        XCTAssertFalse(view.isMoving)
        for layer in view.tree.orbLayers + [view.tree.arcHalation, view.tree.arcSpectrum] {
            XCTAssertNil(layer.animationKeys())
        }
        XCTAssertFalse(view.tree.glow.isHidden)
    }

    func testReduceTransparencyMakesTheGlassSolid() throws {
        let view = GlassBackdropView(theme: .glacier)
        view.style = .init(animates: true, isOpaque: true)
        let tree = view.tree
        XCTAssertTrue(tree.isOpaque)
        XCTAssertFalse(tree.hasAnimations)
        XCTAssertTrue(tree.glow.isHidden)
        XCTAssertTrue(tree.limit.isHidden)
        XCTAssertTrue(view.blur.isHidden, "nothing behind the window shows through solid glass")
        XCTAssertEqual(tree.grainGrid.opacity, 0)
        XCTAssertEqual(try XCTUnwrap(tree.veil.backgroundColor).alpha, 1)

        view.style = .init()
        XCTAssertFalse(tree.isOpaque)
        XCTAssertTrue(tree.hasAnimations)
        XCTAssertFalse(tree.glow.isHidden)
        XCTAssertFalse(tree.limit.isHidden)
        XCTAssertFalse(view.blur.isHidden)
        XCTAssertEqual(tree.grainGrid.opacity, Float(tree.palette.grainOpacity))
        XCTAssertEqual(try XCTUnwrap(tree.veil.backgroundColor).alpha, tree.palette.veil.alpha, accuracy: 0.001)
    }

    /// The system material blurs what is behind the window; the glass sits over it.
    func testBlursWhatIsBehindTheWindowUnderTheGlass() {
        let view = GlassBackdropView(theme: .frosted)
        XCTAssertEqual(view.blur.blendingMode, .behindWindow)
        XCTAssertEqual(view.blur.material, GlassBackdropView.material)
        XCTAssertEqual(view.blur.state, .active, "the glass stays clear while another app is active")
        XCTAssertEqual(view.subviews.first, view.blur, "the blur is the bottom layer")
        XCTAssertEqual(view.subviews.count, 2)
    }

    /// The limit clips what shows through to its gray, as the material bounds its own tone.
    func testBlurLimitClipsWhatShowsThroughTheGlass() throws {
        let view = GlassBackdropView(theme: .dusk)
        for (name, variant, blend) in [
            (NSAppearance.Name.aqua, GlassPalette.Variant.light, "lightenBlendMode"),
            (.darkAqua, .dark, "darkenBlendMode"),
        ] {
            view.appearance = NSAppearance(named: name)
            let tree = view.tree
            XCTAssertEqual(tree.palette.variant, variant)
            XCTAssertEqual(tree.limit.compositingFilter as? String, blend)
            XCTAssertEqual(tree.root.sublayers?.first, tree.limit, "the limit acts on the blur alone")
            let color = try XCTUnwrap(tree.limit.backgroundColor?.components)
            XCTAssertEqual(color[0], tree.palette.blurLimit, accuracy: 0.001)
            XCTAssertEqual(color[0], color[1])
            XCTAssertEqual(color[0], color[2])
            XCTAssertEqual(color[3], 1)
        }
    }

    func testPauseFreezesAndResumeContinues() {
        let tree = GlassLayerTree(palette: .palette(for: .glacier, variant: .dark))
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
        XCTAssertTrue(GlassBackdropView.shouldMove(appIsActive: true, windowIsVisible: true))
        XCTAssertFalse(GlassBackdropView.shouldMove(appIsActive: false, windowIsVisible: true))
        XCTAssertFalse(GlassBackdropView.shouldMove(appIsActive: true, windowIsVisible: false))
        XCTAssertFalse(GlassBackdropView.shouldMove(appIsActive: false, windowIsVisible: false))

        let detached = GlassBackdropView(theme: .glacier)
        XCTAssertTrue(detached.tree.hasAnimations)
        XCTAssertFalse(detached.isMoving, "a view outside a window holds its frame")

        detached.keepsMovingForTesting = true
        XCTAssertTrue(detached.isMoving)
        detached.keepsMovingForTesting = false
        XCTAssertFalse(detached.isMoving)
    }

    func testTakesNoClicksAndStaysOutOfAccessibility() {
        let view = GlassBackdropView(theme: .frosted)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        XCTAssertNil(view.hitTest(NSPoint(x: 150, y: 100)))
        XCTAssertFalse(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityChildren()?.count, 0)
    }

    func testAppearanceAndThemeSelectThePalette() {
        let view = GlassBackdropView(theme: .glacier)
        view.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(view.paletteVariant, .dark)
        XCTAssertEqual(view.tree.palette, .palette(for: .glacier, variant: .dark))
        view.theme = .dusk
        XCTAssertEqual(view.tree.palette, .palette(for: .dusk, variant: .dark))
        view.appearance = NSAppearance(named: .aqua)
        XCTAssertEqual(view.paletteVariant, .light)
        XCTAssertEqual(view.tree.palette, .palette(for: .dusk, variant: .light))
    }

    func testLayoutScalesTheLightAndTilesTheGrain() {
        let view = GlassBackdropView(theme: .glacier)
        view.setFrameSize(NSSize(width: 900, height: 600))
        let tree = view.tree
        for (layer, orb) in zip(tree.orbLayers, tree.motion.orbs) {
            XCTAssertEqual(layer.bounds.width, CGFloat(900 * orb.diameter), accuracy: 0.001)
            XCTAssertEqual(layer.bounds.width, layer.bounds.height)
        }
        XCTAssertEqual(tree.arcSpectrum.bounds.width, CGFloat(900 * tree.motion.arc.radius * 2), accuracy: 0.001)
        let frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        for layer in [tree.limit, tree.glow, tree.veil, tree.sheen, tree.grainGrid] as [CALayer] {
            XCTAssertEqual(layer.frame, frame)
        }
        XCTAssertEqual(view.blur.frame, frame)
        let tile = CGFloat(GlassGrain.tileSize)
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
