import Foundation
@testable import Plainsong
import SwiftUI
import XCTest

final class ASCIIFieldSimulationTests: XCTestCase {
    func testSampleIsDeterministicForIdenticalInputs() {
        let first = ASCIIFieldSimulation.sample(time: 1.75, columns: 48, rows: 24)
        let second = ASCIIFieldSimulation.sample(time: 1.75, columns: 48, rows: 24)

        XCTAssertEqual(first, second)
        XCTAssertFalse(first.cells.isEmpty)
        XCTAssertEqual(first.auroraLobes.count, 3)
    }

    func testSampleRespectsGridBoundsAndGlyphRampRange() {
        let columns = 64
        let rows = 36
        let frame = ASCIIFieldSimulation.sample(time: 3.1, columns: columns, rows: rows)

        XCTAssertEqual(frame.columns, columns)
        XCTAssertEqual(frame.rows, rows)
        XCTAssertFalse(frame.cells.isEmpty)

        for cell in frame.cells {
            XCTAssertTrue((0 ..< columns).contains(cell.column))
            XCTAssertTrue((0 ..< rows).contains(cell.row))
            XCTAssertTrue((0 ..< ASCIIFieldSimulation.glyphRamp.count).contains(cell.glyphIndex))
            XCTAssertTrue((0.0 ... 1.0).contains(cell.intensity))
        }

        for lobe in frame.auroraLobes {
            XCTAssertTrue((0.0 ... 1.0).contains(lobe.centerX))
            XCTAssertTrue((0.0 ... 1.0).contains(lobe.centerY))
            XCTAssertGreaterThan(lobe.radiusFactor, 0)
            XCTAssertGreaterThan(lobe.intensity, 0)
        }
    }

    func testSampleHandlesZeroOrNegativeDimensionsAndNonFiniteTimeSafely() {
        let empty = ASCIIFieldSimulation.sample(time: 0.0, columns: 0, rows: 10)
        XCTAssertTrue(empty.cells.isEmpty)
        XCTAssertEqual(empty.columns, 0)

        let negative = ASCIIFieldSimulation.sample(time: .nan, columns: -4, rows: -2)
        XCTAssertTrue(negative.cells.isEmpty)
        XCTAssertEqual(negative.time, ASCIIFieldSimulation.staticFrameTime)
        XCTAssertEqual(negative.columns, 0)
        XCTAssertEqual(negative.rows, 0)
    }

    func testSampleProducesDiverseGlyphsIncludingCornersAndCrests() {
        let frame = ASCIIFieldSimulation.sample(time: ASCIIFieldSimulation.staticFrameTime, columns: 72, rows: 40)
        let distinctIndices = Set(frame.cells.map(\.glyphIndex))

        XCTAssertGreaterThanOrEqual(distinctIndices.count, 6)
        XCTAssertTrue(frame.cells.contains(where: \.isCrest))
        XCTAssertTrue(frame.cells.contains { !$0.isCrest })
    }

    func testSampleAnimatesAcrossTimeDelta() {
        let frameT0 = ASCIIFieldSimulation.sample(time: 0.0, columns: 60, rows: 32)
        let frameT1 = ASCIIFieldSimulation.sample(time: 2.4, columns: 60, rows: 32)

        XCTAssertNotEqual(frameT0.cells, frameT1.cells)
        XCTAssertNotEqual(frameT0.auroraLobes, frameT1.auroraLobes)
    }

    func testStaticReducedMotionFrameIsRichAndStable() {
        let staticA = ASCIIFieldSimulation.sample(
            time: ASCIIFieldSimulation.staticFrameTime,
            columns: 70,
            rows: 36
        )
        let staticB = ASCIIFieldSimulation.sample(
            time: ASCIIFieldSimulation.staticFrameTime,
            columns: 70,
            rows: 36
        )

        XCTAssertEqual(staticA, staticB)
        XCTAssertGreaterThan(staticA.cells.count, 200)
        XCTAssertTrue(staticA.cells.contains(where: \.isCrest))
    }

    func testPaletteAdaptsForAccessibilityFlags() {
        let regularDark = ASCIIFrostPalette.resolve(
            colorScheme: .dark,
            reduceTransparency: false,
            increaseContrast: false
        )
        let highContrastDark = ASCIIFrostPalette.resolve(
            colorScheme: .dark,
            reduceTransparency: true,
            increaseContrast: true
        )

        XCTAssertTrue(regularDark.isDark)
        XCTAssertFalse(regularDark.reduceTransparency)
        XCTAssertTrue(highContrastDark.reduceTransparency)
        XCTAssertTrue(highContrastDark.increaseContrast)
        XCTAssertGreaterThan(highContrastDark.glyphCrestMaxAlpha, regularDark.glyphCrestMaxAlpha)

        let light = ASCIIFrostPalette.resolve(colorScheme: .light)
        XCTAssertFalse(light.isDark)
        XCTAssertNotEqual(light.primaryText, regularDark.primaryText)
    }
}
