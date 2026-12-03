import Foundation

/// One active cell in the deterministic ASCII interference field.
struct ASCIIGlyphCell: Equatable, Sendable {
    let column: Int
    let row: Int
    let glyphIndex: Int
    let intensity: Double
    let isCrest: Bool
}

/// One soft ambient aurora gradient lobe drifting behind the frosted glass shell.
struct ASCIIAuroraLobe: Equatable, Sendable {
    let centerX: Double
    let centerY: Double
    let radiusFactor: Double
    let intensity: Double
}

/// A deterministic snapshot of the ambient ASCII field at a specific timestamp.
struct ASCIIFieldFrame: Equatable, Sendable {
    let time: Double
    let columns: Int
    let rows: Int
    let cells: [ASCIIGlyphCell]
    let auroraLobes: [ASCIIAuroraLobe]
}

/// One evaluated point in the 2D interference wave field.
struct ASCIIWaveSample: Equatable, Sendable {
    let value: Double
    let gradX: Double
    let gradY: Double
}

/// Pure, deterministic 2D iso-wave ASCII field simulation for the ASCII Frost theme.
///
/// Zero UI framework dependencies so it stays fast, predictable, and directly unit-testable.
enum ASCIIFieldSimulation {
    /// Curated monospaced ASCII & box-drawing glyph ramp ordered from quiet mist to geometric crests.
    static let glyphRamp: [String] = [
        "·", ".", ":", "-", "+", "=", "~", "*", "░", "┌", "┐", "└", "┘", "┼",
    ]

    /// Harmonious static timestamp used when Reduce Motion or static mode is active.
    static let staticFrameTime: Double = 4.2

    /// Minimum normalized wave energy required to emit a visible glyph, leaving editorial breathing room.
    static let visibilityThreshold: Double = 0.26

    /// Threshold above which cells catch the primary cyan/teal crest highlight.
    static let crestThreshold: Double = 0.72

    /// Samples the 2D interference wave field and ambient aurora lobes at `time`.
    static func sample(time: Double, columns: Int, rows: Int) -> ASCIIFieldFrame {
        let clampedTime = time.isFinite ? time : staticFrameTime
        let lobes = auroraLobes(at: clampedTime)

        guard columns > 0, rows > 0 else {
            return ASCIIFieldFrame(
                time: clampedTime,
                columns: max(0, columns),
                rows: max(0, rows),
                cells: [],
                auroraLobes: lobes
            )
        }

        var cells: [ASCIIGlyphCell] = []
        cells.reserveCapacity((columns * rows) / 2)

        for row in 0 ..< rows {
            for col in 0 ..< columns {
                let sample = waveValue(column: col, row: row, time: clampedTime)
                guard sample.value >= visibilityThreshold else { continue }

                let normalized = min(
                    1.0,
                    max(0.0, (sample.value - visibilityThreshold) / (1.0 - visibilityThreshold))
                )
                let glyphIndex = selectGlyphIndex(
                    normalized: normalized,
                    gradX: sample.gradX,
                    gradY: sample.gradY,
                    column: col,
                    row: row
                )
                let isCrest = sample.value >= crestThreshold
                cells.append(
                    ASCIIGlyphCell(
                        column: col,
                        row: row,
                        glyphIndex: glyphIndex,
                        intensity: normalized,
                        isCrest: isCrest
                    )
                )
            }
        }

        return ASCIIFieldFrame(
            time: clampedTime,
            columns: columns,
            rows: rows,
            cells: cells,
            auroraLobes: lobes
        )
    }

    /// Evaluates the smooth interference wave and its approximate spatial gradient at `(column, row, time)`.
    static func waveValue(
        column: Int,
        row: Int,
        time: Double
    ) -> ASCIIWaveSample {
        let colCoord = Double(column)
        let rowCoord = Double(row)

        let phaseA = colCoord * 0.17 + time * 0.34
        let phaseB = rowCoord * 0.19 - time * 0.26
        let phaseC = (colCoord * 0.11 + rowCoord * 0.13) + time * 0.21
        let phaseD = (colCoord * 0.08 - rowCoord * 0.14) - time * 0.17

        let wave1 = sin(phaseA) * cos(phaseB)
        let wave2 = sin(phaseC) * 0.62
        let wave3 = cos(phaseD) * 0.44

        // Normalize into [0, 1] with a gentle topographic contour shaping.
        let combined = (wave1 + wave2 + wave3) / 2.06
        let value = min(1.0, max(0.0, (combined + 1.0) * 0.5))

        let gradX = cos(phaseA) * cos(phaseB) * 0.17
            + cos(phaseC) * 0.62 * 0.11
            - sin(phaseD) * 0.44 * 0.08
        let gradY = -sin(phaseA) * sin(phaseB) * 0.19
            + cos(phaseC) * 0.62 * 0.13
            + sin(phaseD) * 0.44 * 0.14

        return ASCIIWaveSample(value: value, gradX: gradX, gradY: gradY)
    }

    /// Computes three slow-drifting aurora light lobes in normalized `[0, 1]` viewport coordinates.
    static func auroraLobes(at time: Double) -> [ASCIIAuroraLobe] {
        let angleA = time * (2.0 * .pi / 16.0)
        let angleB = time * (2.0 * .pi / 22.0) + 1.4
        let angleC = time * (2.0 * .pi / 28.0) + 3.1

        return [
            ASCIIAuroraLobe(
                centerX: 0.24 + 0.14 * cos(angleA),
                centerY: 0.26 + 0.12 * sin(angleA * 0.8),
                radiusFactor: 0.56,
                intensity: 0.92 + 0.08 * sin(angleA)
            ),
            ASCIIAuroraLobe(
                centerX: 0.76 + 0.13 * sin(angleB),
                centerY: 0.68 + 0.11 * cos(angleB * 0.9),
                radiusFactor: 0.62,
                intensity: 0.88 + 0.12 * cos(angleB)
            ),
            ASCIIAuroraLobe(
                centerX: 0.54 + 0.16 * cos(angleC),
                centerY: 0.18 + 0.10 * sin(angleC),
                radiusFactor: 0.46,
                intensity: 0.78 + 0.14 * sin(angleC * 1.1)
            ),
        ]
    }

    /// Selects a glyph from `glyphRamp`, orienting box-drawing corners along local wave gradients.
    private static func selectGlyphIndex(
        normalized: Double,
        gradX: Double,
        gradY: Double,
        column: Int,
        row: Int
    ) -> Int {
        switch normalized {
        case ..<0.16:
            (column + row).isMultiple(of: 2) ? 0 : 1 // · or .
        case ..<0.32:
            2 // :
        case ..<0.44:
            abs(gradX) > abs(gradY) ? 3 : 6 // - or ~
        case ..<0.58:
            (column &+ row).isMultiple(of: 3) ? 5 : 4 // = or +
        case ..<0.70:
            8 // ░
        case ..<0.86:
            cornerGlyphIndex(gradX: gradX, gradY: gradY)
        case ..<0.94:
            7 // *
        default:
            13 // ┼
        }
    }

    private static func cornerGlyphIndex(gradX: Double, gradY: Double) -> Int {
        let east = gradX >= 0
        let south = gradY >= 0
        switch (east, south) {
        case (true, true):
            return 9 // ┌
        case (false, true):
            return 10 // ┐
        case (true, false):
            return 11 // └
        case (false, false):
            return 12 // ┘
        }
    }
}
