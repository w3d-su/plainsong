import Foundation
import MarkdownCore
@testable import PreviewKit
import XCTest

@MainActor
final class PreviewThemeBridgeTests: XCTestCase {
    private static let asciiFrostThemes = [
        "ascii-frost",
        "ascii-frost-dark",
        "ascii-frost-light",
        "ascii-frost-static",
        "ascii-frost-dark-static",
        "ascii-frost-light-static",
    ]

    func testASCIIFrostThemeIdentifiersRoundTripThroughBridgeMessagesWithoutProtocolChange() throws {
        XCTAssertEqual(PreviewBridge.protocolVersion, 8)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for theme in Self.asciiFrostThemes {
            let setThemeMessage = BridgeMessage.setTheme(
                SetThemePayload(theme: theme, allowRemoteImages: false)
            )
            let setThemeDecoded = try decoder.decode(
                BridgeMessage.self,
                from: encoder.encode(setThemeMessage)
            )
            XCTAssertEqual(setThemeDecoded, setThemeMessage)

            let renderMessage = BridgeMessage.render(
                RenderPayload(
                    renderID: 1,
                    version: 0,
                    fileKind: .md,
                    text: "# ASCII Frost",
                    baseDir: nil,
                    theme: theme,
                    allowRemoteImages: false,
                    assetRootID: "root-frost"
                )
            )
            let renderDecoded = try decoder.decode(
                BridgeMessage.self,
                from: encoder.encode(renderMessage)
            )
            XCTAssertEqual(renderDecoded, renderMessage)
        }
    }

    func testPreviewControllerDispatchesASCIIFrostThemesAndCarriesThemInRenders() {
        let controller = PreviewController(previewIndexURL: nil)
        defer { controller.invalidate() }

        var sentThemes: [SetThemePayload] = []
        var sentRenders: [RenderPayload] = []
        controller.bridgeTransportOverrideForTesting = { message, completion in
            switch message {
            case let .setTheme(payload):
                sentThemes.append(payload)
            case let .render(payload):
                sentRenders.append(payload)
            default:
                break
            }
            completion?(true)
        }

        controller.receive(.ready(ReadyPayload(protocolVersion: PreviewBridge.protocolVersion)))
        sentThemes.removeAll()

        for theme in Self.asciiFrostThemes {
            controller.setTheme(theme)
            controller.setTheme(theme)
        }

        XCTAssertEqual(sentThemes.map(\.theme), Self.asciiFrostThemes)
        XCTAssertTrue(sentThemes.allSatisfy { !$0.allowRemoteImages })

        let renderID = controller.renderForTesting(
            DocumentTextChange(
                text: "# Frost Check",
                version: 1,
                fileKind: .markdown,
                fileURL: nil
            )
        )
        XCTAssertEqual(sentRenders.last?.renderID, renderID)
        XCTAssertEqual(sentRenders.last?.theme, Self.asciiFrostThemes.last)
    }

    func testPreviewControllerAppliesASCIIFrostThemesInLivePreviewBundle() async throws {
        let controller = try PreviewController(previewIndexURL: PreviewBundleFixture.indexURL())
        defer { controller.invalidate() }

        try await PreviewHostedTestWait.until("preview bridge ready") {
            controller.isReady
        }

        controller.setTheme("ascii-frost-dark")
        try await PreviewHostedTestWait.until("ascii-frost-dark theme applied") {
            let applied = try await PreviewHostedTestWait.javascript(
                """
                [
                  document.documentElement.dataset.theme,
                  getComputedStyle(document.documentElement).getPropertyValue('--preview-bg').trim(),
                  getComputedStyle(document.documentElement).getPropertyValue('--preview-accent').trim()
                ]
                """,
                in: controller.webView
            ) as? [String]
            return applied == ["ascii-frost-dark", "#0a1017", "#5eead4"]
        }

        controller.setTheme("ascii-frost-light-static")
        try await PreviewHostedTestWait.until("ascii-frost-light-static theme applied without animation") {
            let applied = try await PreviewHostedTestWait.javascript(
                """
                [
                  document.documentElement.dataset.theme,
                  getComputedStyle(document.documentElement).getPropertyValue('--preview-bg').trim(),
                  getComputedStyle(document.documentElement).getPropertyValue('--preview-accent').trim(),
                  getComputedStyle(document.body, '::before').animationName
                ]
                """,
                in: controller.webView
            ) as? [String]
            return applied == ["ascii-frost-light-static", "#f1f7fa", "#0f766e", "none"]
        }
    }
}
