import AppKit
@testable import EditorKit
import XCTest

/// Renders a glass theme's smooth layers over what may show through them from behind the
/// window, and collects the colors text sits on. The film grain, the top layer, is left out
/// of the render and applied to those colors as `GlassGrainModel`.
///
/// The system material blurs whatever is behind the window, so a test cannot know what it
/// shows. The blur limit clips it to black through the limit (dark glass) or the limit
/// through white (light glass); the sampler renders over both ends of that range. Every
/// color between them composites to a color between the two results.
///
/// The animations only move the orbs and the arc (anchor drift), scale the arc, and dim the
/// orbs and the arc (breathe). Every pose here is drawn at full brightness, so the frames
/// sampled are at least as bright (dark palette) or as dark (light palette) as any frame on
/// screen. Window shapes from ultra-wide to portrait change how the orbs overlap.
@MainActor
enum GlassBackdropSampler {
    struct LuminanceRange {
        /// Relative luminances.
        var darkest: Double
        var brightest: Double

        /// The lowest WCAG contrast `foreground` has against any luminance in the range.
        func minimumContrast(of foreground: GlassRGBA) -> Double {
            let text = foreground.relativeLuminance
            if text >= brightest {
                return (text + 0.05) / (brightest + 0.05)
            }
            if text <= darkest {
                return (darkest + 0.05) / (text + 0.05)
            }
            return 1
        }
    }

    /// What text sits on: the smooth colors a theme renders, under its film grain.
    struct Backdrop {
        var colors: [GlassRGBA]
        var grain: GlassGrainModel

        struct Ranges {
            /// With the grain averaged over its tile: the backdrop's luminance around a glyph.
            var average: LuminanceRange
            /// Under the single strongest dark speck and the single strongest light one.
            var speck: LuminanceRange
        }

        /// The darkest and brightest the backdrop gets, with `overlay` (a text run's
        /// background, such as inline code) composited over the grain.
        func ranges(under overlay: GlassRGBA? = nil) throws -> Ranges {
            _ = try XCTUnwrap(colors.first)
            // Luminance is a sum over the three channels, and the grain and an overlay blend
            // each channel on its own, so the tile's mean luminance over a color is the sum of
            // three per-channel means. The render is 8-bit, so each channel has few levels.
            var channelMeans: [[Int: Double]] = [[:], [:], [:]]
            func channelMean(of color: GlassRGBA, channel: Int) -> Double {
                let part = color.keeping(channel: channel)
                let level = Int(((part.red + part.green + part.blue) * 255).rounded())
                if let known = channelMeans[channel][level] {
                    return known
                }
                let top = overlay?.keeping(channel: channel)
                let value = grain.specks.reduce(0.0) { sum, speck in
                    let grained = speck.color.keeping(channel: channel).composited(over: part)
                    return sum + speck.share * (top?.composited(over: grained) ?? grained).relativeLuminance
                }
                channelMeans[channel][level] = value
                return value
            }
            func luminance(of color: GlassRGBA, under speck: GlassRGBA) -> Double {
                let grained = speck.composited(over: color)
                return (overlay?.composited(over: grained) ?? grained).relativeLuminance
            }
            // The grain tile is the same for every rendered color. Find its two extremes once.
            let strongestDark = grain.strongestDark
            let strongestLight = grain.strongestLight
            var average = LuminanceRange(darkest: .infinity, brightest: -.infinity)
            var speck = average
            for color in colors {
                let mean = (0 ..< 3).reduce(0.0) { $0 + channelMean(of: color, channel: $1) }
                average.darkest = min(average.darkest, mean)
                average.brightest = max(average.brightest, mean)
                speck.darkest = min(speck.darkest, luminance(of: color, under: strongestDark))
                speck.brightest = max(speck.brightest, luminance(of: color, under: strongestLight))
            }
            return Ranges(average: average, speck: speck)
        }
    }

    static let sizes = [
        CGSize(width: 240, height: 160),
        CGSize(width: 200, height: 200),
        CGSize(width: 160, height: 240),
        CGSize(width: 300, height: 100),
    ]

    /// The two ends of what may show through the glass under its blur limit.
    static func surfaces(under palette: GlassPalette) -> [GlassRGBA] {
        let limit = GlassRGBA(red: palette.blurLimit, green: palette.blurLimit, blue: palette.blurLimit)
        switch palette.variant {
        case .light:
            return [limit, GlassRGBA(hex: 0xFFFFFF)]
        case .dark:
            return [GlassRGBA(hex: 0x000000), limit]
        }
    }

    /// Every distinct color the smooth layers render over all surfaces, sizes and poses,
    /// with the grain the backdrop draws over them.
    static func backdrop(of palette: GlassPalette, opaque: Bool = false) throws -> Backdrop {
        let tree = GlassLayerTree(palette: palette)
        tree.setOpaque(opaque)
        // The model composites the grain over the rendered colors, as the top layer does.
        XCTAssertIdentical(tree.root.sublayers?.last, tree.grainGrid)
        let tile = try XCTUnwrap(tree.grainTile.contents) as AnyObject
        XCTAssertTrue(tile === GlassGrain.tile, "the model reads the tile the layer shows")
        let grain = GlassGrainModel(opacity: Double(tree.grainGrid.opacity))
        tree.grainGrid.isHidden = true
        // `render(in:)` draws no compositing filter; the surfaces already sit within the limit.
        tree.limit.isHidden = true
        // Without light, or under Reduce Transparency's solid veil, only the sheen varies.
        let allPoses = poses(motion: tree.motion)
        let poses = opaque || palette.glow == nil ? Array(allPoses.prefix(1)) : allPoses
        var packed = Set<UInt32>()
        for surface in surfaces(under: palette) {
            for size in sizes {
                for pose in poses {
                    try render(tree, over: surface, size: size, pose: pose, into: &packed)
                }
            }
        }
        let colors = packed.map { value in
            let alpha = Double(value & 0xFF) / 255
            func channel(_ shift: UInt32) -> Double {
                min(1, Double((value >> shift) & 0xFF) / 255 / alpha)
            }
            return GlassRGBA(red: channel(24), green: channel(16), blue: channel(8), alpha: 1)
        }
        return Backdrop(colors: colors, grain: grain)
    }

    struct Pose {
        var orbKeyframes: [Int]
        var arcKeyframe: Int
        var arcScale: Double
    }

    /// Each drift keyframe for every orb at once, then seeded mixes of keyframes, since the
    /// orbs drift on unrelated periods.
    static func poses(motion: GlassMotion) -> [Pose] {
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
        _ tree: GlassLayerTree,
        over surface: GlassRGBA,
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
            layer.anchorPoint = tree.motion.anchor(orb.drift[pose.orbKeyframes[index]])
            layer.opacity = Float(orb.breathe.upperBound)
        }
        let arc = tree.motion.arc
        for layer in [tree.arcHalation, tree.arcSpectrum] {
            layer.anchorPoint = tree.motion.anchor(arc.drift[pose.arcKeyframe])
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
        // What the material shows through the glass, then the glass over it.
        context.setFillColor(surface.cgColor)
        context.fill(bounds)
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

/// The film grain as text meets it. The backdrop draws it last: a static tile of white and
/// black specks, one point wide, under the grain layer's opacity.
///
/// There are as many light specks as dark, so averaged over the tile the grain pulls a
/// pixel toward mid-gray: light glass gets a little darker and dark glass a little lighter.
/// That average is the backdrop's luminance around a glyph. A single speck differs from it
/// by much more, but only over its own point.
struct GlassGrainModel {
    struct Speck {
        /// White or black, with the speck's alpha under the layer's opacity.
        var color: GlassRGBA
        /// The share of the tile's pixels that are this speck.
        var share: Double
    }

    /// Every distinct speck of the tile, clear pixels included.
    let specks: [Speck]

    init(opacity: Double, bytes: [UInt8] = GlassGrain.tileBytes()) {
        var counts: [UInt16: Int] = [:]
        for pixel in stride(from: 0, to: bytes.count, by: 4) {
            // Without opacity every pixel is the same clear speck.
            let white: UInt16 = opacity > 0 && bytes[pixel] > 0 ? 0x100 : 0
            let alpha: UInt16 = opacity > 0 ? UInt16(bytes[pixel + 3]) : 0
            counts[white | alpha, default: 0] += 1
        }
        let pixelCount = Double(bytes.count / 4)
        specks = counts.sorted { $0.key < $1.key }.map { key, count in
            let value: Double = key & 0x100 == 0 ? 0 : 1
            let alpha = Double(key & 0xFF) / 255 * opacity
            return Speck(
                color: GlassRGBA(red: value, green: value, blue: value, alpha: alpha),
                share: Double(count) / pixelCount
            )
        }
    }

    var strongestDark: GlassRGBA {
        strongest(value: 0)
    }

    var strongestLight: GlassRGBA {
        strongest(value: 1)
    }

    private func strongest(value: Double) -> GlassRGBA {
        specks.map(\.color).filter { $0.red == value }.max { $0.alpha < $1.alpha }
            ?? GlassRGBA(red: value, green: value, blue: value, alpha: 0)
    }
}

private extension GlassRGBA {
    /// The color with every other channel at zero. Relative luminance is the sum of a
    /// color's three such parts, and source-over keeps a zero channel at zero.
    func keeping(channel: Int) -> GlassRGBA {
        GlassRGBA(
            red: channel == 0 ? red : 0,
            green: channel == 1 ? green : 0,
            blue: channel == 2 ? blue : 0,
            alpha: alpha
        )
    }
}
