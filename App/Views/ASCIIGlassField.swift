import AppKit

/// Still artwork for the ASCII Glass backdrop. Layers scroll these images;
/// nothing here redraws on a timer.
enum ASCIIGlassField {
    static let tileSize = CGSize(width: 168, height: 336)

    static func glyphTile() -> NSImage {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        let alphabet = Array("·:+*#/=~^01AF<>[]{}")
        let columnCount = 12
        let rowCount = 21
        let cellWidth = tileSize.width / CGFloat(columnCount)
        let rowHeight = tileSize.height / CGFloat(rowCount)

        return NSImage(size: tileSize, flipped: true) { _ in
            var seed: UInt64 = 0xA5C1_7E3D
            func nextRandom() -> UInt64 {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                return seed
            }
            for row in 0 ..< rowCount {
                for column in 0 ..< columnCount {
                    let roll = nextRandom() % 100
                    guard roll <= 22 else { continue }
                    let character = alphabet[Int(nextRandom() % UInt64(alphabet.count))]
                    let alpha: CGFloat = if roll < 4 {
                        0.70
                    } else if roll < 10 {
                        0.38
                    } else {
                        0.18
                    }
                    let color = NSColor(srgbRed: 0.72, green: 1, blue: 0.84, alpha: alpha)
                    (String(character) as NSString).draw(
                        at: CGPoint(x: CGFloat(column) * cellWidth, y: CGFloat(row) * rowHeight),
                        withAttributes: [
                            .font: font,
                            .foregroundColor: color,
                        ]
                    )
                }
            }
            return true
        }
    }

    /// Identical tiles, repeated, so a one-tile vertical shift has no seam.
    static func glyphField(tile: NSImage) -> CAReplicatorLayer {
        let cell = CALayer()
        cell.contents = tile
        cell.contentsScale = 2
        cell.frame = CGRect(origin: .zero, size: tileSize)
        cell.contentsGravity = .resize

        let vertical = CAReplicatorLayer()
        vertical.instanceCount = 3
        vertical.instanceTransform = CATransform3DMakeTranslation(0, tileSize.height, 0)
        vertical.addSublayer(cell)

        let horizontal = CAReplicatorLayer()
        horizontal.instanceCount = 24
        horizontal.instanceTransform = CATransform3DMakeTranslation(tileSize.width, 0, 0)
        horizontal.addSublayer(vertical)
        horizontal.frame = CGRect(
            x: -24,
            y: -tileSize.height,
            width: tileSize.width * 24,
            height: tileSize.height * 3
        )
        return horizontal
    }

    static func aurora(color: NSColor, diameter: CGFloat) -> CAGradientLayer {
        let layer = CAGradientLayer()
        layer.type = .radial
        layer.colors = [
            color.cgColor,
            color.withAlphaComponent(0).cgColor,
        ]
        layer.locations = [0, 1]
        layer.startPoint = CGPoint(x: 0.5, y: 0.5)
        layer.endPoint = CGPoint(x: 1, y: 1)
        layer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        layer.compositingFilter = "screenBlendMode"
        return layer
    }

    static func scanlines() -> CAReplicatorLayer {
        let line = CALayer()
        line.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.16).cgColor
        line.frame = CGRect(x: 0, y: 0, width: 8000, height: 1)
        let replicator = CAReplicatorLayer()
        replicator.instanceCount = 2000
        replicator.instanceTransform = CATransform3DMakeTranslation(0, 4, 0)
        replicator.addSublayer(line)
        return replicator
    }

    static func beam() -> CAGradientLayer {
        let beam = CAGradientLayer()
        let glow = NSColor(srgbRed: 0.78, green: 1, blue: 0.88, alpha: 1)
        beam.colors = [
            glow.withAlphaComponent(0).cgColor,
            glow.withAlphaComponent(0.08).cgColor,
            glow.withAlphaComponent(0.55).cgColor,
            glow.withAlphaComponent(0.08).cgColor,
            glow.withAlphaComponent(0).cgColor,
        ]
        beam.locations = [0, 0.35, 0.5, 0.65, 1]
        beam.startPoint = CGPoint(x: 0, y: 0.5)
        beam.endPoint = CGPoint(x: 1, y: 0.5)
        beam.compositingFilter = "screenBlendMode"
        return beam
    }

    static func vignette() -> CAGradientLayer {
        let vignette = CAGradientLayer()
        vignette.type = .radial
        vignette.colors = [
            NSColor.clear.cgColor,
            NSColor(srgbRed: 0, green: 0.02, blue: 0.015, alpha: 0.55).cgColor,
        ]
        vignette.locations = [0.45, 1]
        vignette.startPoint = CGPoint(x: 0.5, y: 0.45)
        vignette.endPoint = CGPoint(x: 1, y: 1)
        return vignette
    }
}
