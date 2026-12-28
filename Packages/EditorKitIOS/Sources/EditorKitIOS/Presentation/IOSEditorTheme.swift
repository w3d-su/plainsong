import SyntaxKit
import UIKit

public enum IOSEditorFont {
    public static let system = "System Monospaced"
    private static let candidates = [
        ("Menlo", "Menlo-Regular"), ("Courier New", "CourierNewPSMT"), ("SF Mono", "SFMono-Regular"),
    ]

    public static func availableTitles() -> [String] {
        [system] + candidates
            .compactMap { (UIFont(name: $0.0, size: 13) ?? UIFont(name: $0.1, size: 13)) != nil ? $0.0 : nil }
    }

    public static func resolved(_ title: String) -> String {
        availableTitles().contains(title) ? title : system
    }

    public static func isSystem(_ title: String) -> Bool {
        title.isEmpty || title == system
    }

    public static func font(named title: String, size: CGFloat) -> UIFont {
        if !isSystem(title),
           let font = UIFont(name: title, size: size)
           ?? candidates.first(where: { $0.0 == title }).flatMap({ UIFont(name: $0.1, size: size) })
        { return font }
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

    private static let defaultFont = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    public static let light = IOSEditorTheme(
        identifier: "default-light", background: .systemBackground, baseFont: defaultFont, baseColor: .label
    )
    public static let dark = IOSEditorTheme(
        identifier: "default-dark", background: .black, baseFont: defaultFont, baseColor: .white
    )

    public let identifier: String, background: UIColor, baseFont: UIFont, baseColor: UIColor, palette: Palette
    private let boldFont: UIFont, italicFont: UIFont

    public init(
        identifier: String, background: UIColor, baseFont: UIFont,
        baseColor: UIColor, palette: Palette = .plainsong
    ) {
        self.identifier = identifier; self.background = background
        self.baseFont = baseFont; self.baseColor = baseColor; self.palette = palette
        let customBold = !baseFont.fontName.hasPrefix(".")
            ? baseFont.fontDescriptor.withSymbolicTraits(.traitBold)
            .map { UIFont(descriptor: $0, size: baseFont.pointSize) }
            .flatMap { $0.fontDescriptor.symbolicTraits.contains(.traitBold) ? $0 : nil } : nil
        boldFont = customBold ?? UIFont.monospacedSystemFont(ofSize: baseFont.pointSize, weight: .bold)
        italicFont = baseFont.fontDescriptor.withSymbolicTraits(.traitItalic)
            .map { UIFont(descriptor: $0, size: baseFont.pointSize) } ?? baseFont
    }

    func gutterColor(current: Bool) -> UIColor {
        current ? baseColor : (palette == .graphite ? .tertiaryLabel : .secondaryLabel)
    }

    func color(for kind: MarkdownSyntaxToken.Kind) -> UIColor {
        let graphite = palette == .graphite
        return switch kind {
        case .headingMarker, .headingText: graphite ? .tintColor : .systemBlue
        case .strong, .tableHeader: baseColor
        case .emphasis, .tableDelimiter, .tablePipe, .tsxPunctuation: .secondaryLabel
        case .inlineCode, .codeBlock, .codeFenceMarker, .codeFenceInfo, .mdxSource:
            graphite ? .systemIndigo : .systemOrange
        case .linkText, .linkDestination: graphite ? .link : .systemBlue
        case .listMarker, .quoteMarker: graphite ? .systemGray : .systemIndigo
        case .frontmatter, .frontmatterKey: graphite ? .systemBrown : .systemPurple
        default: tsxColor(for: kind, graphite: graphite)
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
        let size = min(24, max(10, pointSize.rounded())), dark = appearance == .dark
        if abs(size - 13) < 0.5, palette == .plainsong,
           IOSEditorFont.isSystem(fontName) { return dark ? .dark : .light }
        let id = "\(palette == .graphite ? "graphite" : "default")-\(dark ? "dark" : "light")"
            + "-\(Int(size))-\(IOSEditorFont.resolved(fontName))"
        return IOSEditorTheme(
            identifier: id, background: dark ? .black : .systemBackground,
            baseFont: IOSEditorFont.font(named: fontName, size: size),
            baseColor: dark ? .white : .label, palette: palette
        )
    }
}
