import CoreGraphics
import Foundation

/// The film grain tile: light and dark specks on transparency, made once and tiled by the
/// backdrop. Seeded, so every launch (and every test) gets the same grain.
///
/// Each pixel draws an approximately normal value (the mean of three uniforms). Above the
/// middle it is a white speck, below it a black one, with alpha growing with the distance
/// from the middle. White and black balance, so the grain textures the glass without a
/// cast of its own, and it also dithers the banding of the soft gradients below. Averaged
/// over the tile it still moves a pixel toward mid-gray, about 3% of the way at the
/// palettes' grain opacities, which `GlassContrastTests` counts against the text colors.
enum GlassGrain {
    /// Tile width and height, in pixels. Shown at one pixel per point, so each speck spans
    /// two device pixels on a Retina display: coarse enough to read as film, not as noise.
    static let tileSize = 192
    /// The strongest speck's alpha before the layer's own opacity.
    static let peakAlpha = 0.9
    static let seed: UInt64 = 0x5EED_F11A_6A1A
    static let tile = makeTile()

    /// Premultiplied RGBA bytes of the tile.
    static func tileBytes(size: Int = tileSize, seed: UInt64 = seed) -> [UInt8] {
        var generator = SplitMix64(seed: seed)
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        for pixel in 0 ..< size * size {
            let sample = (generator.nextUnit() + generator.nextUnit() + generator.nextUnit()) / 3
            let signed = (sample - 0.5) * 2
            let alpha = min(1, abs(signed) * 1.6) * peakAlpha
            let alphaByte = UInt8((alpha * 255).rounded())
            let channel: UInt8 = signed > 0 ? alphaByte : 0
            bytes[pixel * 4] = channel
            bytes[pixel * 4 + 1] = channel
            bytes[pixel * 4 + 2] = channel
            bytes[pixel * 4 + 3] = alphaByte
        }
        return bytes
    }

    static func makeTile(size: Int = tileSize, seed: UInt64 = seed) -> CGImage? {
        let bytes = tileBytes(size: size, seed: seed)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: size,
            height: size,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// Small, fast, seedable generator (Steele, Lea and Flood's SplitMix64).
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    /// Uniform in 0..<1, from the top 53 bits.
    mutating func nextUnit() -> Double {
        Double(next() >> 11) / Double(UInt64(1) << 53)
    }
}
