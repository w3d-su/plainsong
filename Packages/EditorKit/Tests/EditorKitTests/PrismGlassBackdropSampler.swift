import AppKit
@testable import EditorKit
import XCTest

/// Renders the Prism Glass backdrop without its grain and collects the colors text sits on.
///
/// The animations only move the orbs and the arc (anchor drift), scale the arc, and dim the
/// orbs and the arc (breathe). Every pose here is drawn at full brightness, so the frames
/// sampled are at least as bright (dark palette) or as dark (light palette) as any frame on
/// screen. Window shapes from ultra-wide to portrait change how the orbs overlap.
@MainActor
enum PrismGlassBackdropSampler {
    struct LuminanceRange {
        var darkest: PrismGlassRGBA
        var brightest: PrismGlassRGBA

        /// The lowest WCAG contrast `foreground` has against any color in the range.
        func minimumContrast(of foreground: PrismGlassRGBA) -> Double {
            let text = foreground.relativeLuminance
            let low = darkest.relativeLuminance
            let high = brightest.relativeLuminance
            if text >= high {
                return (text + 0.05) / (high + 0.05)
            }
            if text <= low {
                return (low + 0.05) / (text + 0.05)
            }
            return 1
        }
    }

    static let sizes = [
        CGSize(width: 240, height: 160),
        CGSize(width: 200, height: 200),
        CGSize(width: 160, height: 240),
        CGSize(width: 300, height: 100),
    ]

    /// Every distinct color the backdrop renders over all sizes and poses.
    static func colors(of palette: PrismGlassPalette, opaque: Bool = false) throws -> [PrismGlassRGBA] {
        let tree = PrismGlassLayerTree(palette: palette)
        tree.setOpaque(opaque)
        tree.grainGrid.isHidden = true
        // Reduce Transparency hides the light, so only the sheen varies across the window.
        let poses = opaque ? Array(poses(motion: tree.motion).prefix(1)) : poses(motion: tree.motion)
        var packed = Set<UInt32>()
        for size in sizes {
            for pose in poses {
                try render(tree, size: size, pose: pose, into: &packed)
            }
        }
        return packed.map { value in
            let alpha = Double(value & 0xFF) / 255
            func channel(_ shift: UInt32) -> Double {
                min(1, Double((value >> shift) & 0xFF) / 255 / alpha)
            }
            return PrismGlassRGBA(red: channel(24), green: channel(16), blue: channel(8), alpha: 1)
        }
    }

    /// The darkest and brightest of `colors`, with `overlay` (a text run's background, such
    /// as inline code) composited over each.
    static func range(of colors: [PrismGlassRGBA], overlay: PrismGlassRGBA? = nil) throws -> LuminanceRange {
        let shown = overlay.map { overlay in colors.map { overlay.composited(over: $0) } } ?? colors
        let darkest = try XCTUnwrap(shown.min { $0.relativeLuminance < $1.relativeLuminance })
        let brightest = try XCTUnwrap(shown.max { $0.relativeLuminance < $1.relativeLuminance })
        return LuminanceRange(darkest: darkest, brightest: brightest)
    }

    struct Pose {
        var orbKeyframes: [Int]
        var arcKeyframe: Int
        var arcScale: Double
    }

    /// Each drift keyframe for every orb at once, then seeded mixes of keyframes, since the
    /// orbs drift on unrelated periods.
    static func poses(motion: PrismGlassMotion) -> [Pose] {
        let orbCounts = motion.orbs.map(\.drift.count)
        let arcCount = motion.arc.drift.count
        let swell = [motion.arc.swell.lowerBound, motion.arc.swell.upperBound]
        var poses: [Pose] = []
        for keyframe in 0 ..< (orbCounts.max() ?? 1) {
            for scale in swell {
                poses.append(Pose(
                    orbKeyframes: orbCounts.map { min(keyframe, $0 - 1) },
                    arcKeyframe: min(keyframe, arcCount - 1),
                    arcScale: scale
                ))
            }
        }
        var generator = SplitMix64(seed: 0xC0FFEE)
        for _ in 0 ..< 8 {
            poses.append(Pose(
                orbKeyframes: orbCounts.map { Int(generator.next() % UInt64($0)) },
                arcKeyframe: Int(generator.next() % UInt64(arcCount)),
                arcScale: swell[Int(generator.next() % 2)]
            ))
        }
        return poses
    }

    private static func render(
        _ tree: PrismGlassLayerTree,
        size: CGSize,
        pose: Pose,
        into packed: inout Set<UInt32>
    ) throws {
        let bounds = CGRect(origin: .zero, size: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tree.root.frame = bounds
        tree.layout(bounds: bounds, contentsScale: 1)
        for (index, (layer, orb)) in zip(tree.orbLayers, tree.motion.orbs).enumerated() {
            layer.anchorPoint = tree.anchor(orb.drift[pose.orbKeyframes[index]])
            layer.opacity = Float(orb.breathe.upperBound)
        }
        let arc = tree.motion.arc
        for layer in [tree.arcHalation, tree.arcSpectrum] {
            layer.anchorPoint = tree.anchor(arc.drift[pose.arcKeyframe])
            layer.setAffineTransform(CGAffineTransform(scaleX: pose.arcScale, y: pose.arcScale))
            layer.opacity = Float(arc.breathe.upperBound)
        }
        CATransaction.commit()

        let width = Int(size.width)
        let height = Int(size.height)
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        tree.root.render(in: context)
        let words = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
        for index in stride(from: 0, to: width * height * 4, by: 4) where words[index + 3] > 0 {
            packed.insert(
                UInt32(words[index]) << 24 | UInt32(words[index + 1]) << 16
                    | UInt32(words[index + 2]) << 8 | UInt32(words[index + 3])
            )
        }
    }
}
