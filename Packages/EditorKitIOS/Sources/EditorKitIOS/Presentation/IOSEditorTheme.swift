import SyntaxKit
import UIKit

public enum IOSEditorFont {
    public static let system = "System Monospaced"

    private static let candidates: [(title: String, names: [String])] = [
        (system, []),
        ("Menlo", ["Menlo", "Menlo-Regular"]),
        ("Courier New", ["Courier New", "CourierNewPSMT"]),
        ("SF Mono", ["SF Mono", "SFMono-Regular"]),
    ]

    public static func availableTitles() -> [String] {
        candidates.compactMap {
            $0.title == system || $0.names.contains { UIFont(name: $0, size: 13) != nil } ? $0.title : nil
        }
    }

    public static func resolved(_ title: String) -> String {
        availableTitles().contains(title) ? title : system
    }

    public static func isSystem(_ title: String) -> Bool {
        title.isEmpty || title == system
    }

    public static func font(named title: String, size: CGFloat) -> UIFont {
        if !isSystem(title) {
            let names = candidates.first { $0.title == title }?.names ?? [title]
            for name in names {
                if let font = UIFont(name: name, size: size) { return font }
            }
        }
        return UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }
}

public struct IOSEditorTheme: Equatable, Sendable {
    public enum Palette: String, CaseIterable, Identifiable, Equatable, Sendable {
        case plainsong, graphite
        public var id: String {
            rawValue
        }
    }

    public let identifier: String
    public let background: UIColor
    public let baseFont: UIFont
    public let baseColor: UIColor
    public let palette: Palette
    private let boldFont: UIFont
    private let italicFont: UIFont

    public init(
        identifier: String, background: UIColor, baseFont: UIFont,
        baseColor: UIColor, palette: Palette = .plainsong
    ) {
        self.identifier = identifier; self.background = background
        self.baseFont = baseFont; self.baseColor = baseColor; self.palette = palette
        boldFont = Self.deriveBoldFont(from: baseFont)
        italicFont = baseFont.fontDescriptor.withSymbolicTraits(.traitItalic)
            .map { UIFont(descriptor: $0, size: baseFont.pointSize) } ?? baseFont
    }

    public static let light = IOSEditorTheme(
        identifier: "default-light", background: .systemBackground,
        baseFont: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular), baseColor: .label
    )

    public static let dark = IOSEditorTheme(
        identifier: "default-dark", background: .black,
        baseFont: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular), baseColor: .white
    )

    func gutterColor(current: Bool) -> UIColor {
        current ? baseColor : (palette == .graphite ? .tertiaryLabel : .secondaryLabel)
    }

    var gutterBandColor: UIColor {
        .quaternarySystemFill
    }

    func color(for kind: MarkdownSyntaxToken.Kind) -> UIColor {
        let graphite = palette == .graphite
        switch kind {
        case .headingMarker, .headingText: return graphite ? .tintColor : .systemBlue
        case .strong, .tableHeader: return baseColor
        case .emphasis, .tableDelimiter, .tablePipe, .tsxPunctuation: return .secondaryLabel
        case .inlineCode, .codeBlock, .codeFenceMarker, .codeFenceInfo, .mdxSource:
            return graphite ? .systemIndigo : .systemOrange
        case .linkText, .linkDestination: return graphite ? .link : .systemBlue
        case .listMarker, .quoteMarker: return graphite ? .systemGray : .systemIndigo
        case .frontmatter, .frontmatterKey: return graphite ? .systemBrown : .systemPurple
        default: return tsxColor(for: kind, graphite: graphite)
        }
    }

    private func tsxColor(for kind: MarkdownSyntaxToken.Kind, graphite: Bool) -> UIColor {
        switch kind {
        case .tsxKeyword: graphite ? .systemPurple : .systemPink
        case .tsxString: .systemGreen
        case .tsxTag: .systemBlue
        case .tsxAttribute: .systemTeal
        default: baseColor
        }
    }

    func font(for kind: MarkdownSyntaxToken.Kind) -> UIFont {
        switch kind {
        case .headingText, .headingMarker, .strong, .tableHeader, .tsxKeyword, .tsxTag: boldFont
        case .emphasis: italicFont
        default: baseFont
        }
    }

    public static func reading(
        appearance: UIUserInterfaceStyle, pointSize: CGFloat,
        fontName: String = IOSEditorFont.system, palette: Palette = .plainsong
    ) -> IOSEditorTheme {
        let size = min(24, max(10, pointSize.rounded()))
        if abs(size - 13) < 0.5, palette == .plainsong, IOSEditorFont.isSystem(fontName) {
            return appearance == .dark ? .dark : .light
        }
        let dark = appearance == .dark
        let name = palette == .graphite ? "graphite" : "default"
        return IOSEditorTheme(
            identifier: "\(name)-\(dark ? "dark" : "light")-\(Int(size))-\(IOSEditorFont.resolved(fontName))",
            background: dark ? .black : .systemBackground,
            baseFont: IOSEditorFont.font(named: fontName, size: size),
            baseColor: dark ? .white : .label,
            palette: palette
        )
    }

    private static func deriveBoldFont(from font: UIFont) -> UIFont {
        if !font.fontName.hasPrefix("."),
           let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold)
        {
            let candidate = UIFont(descriptor: descriptor, size: font.pointSize)
            if candidate.fontDescriptor.symbolicTraits.contains(.traitBold) { return candidate }
        }
        return UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .bold)
    }
}
