import Foundation

/// The six glass palettes. The glow sits at about a third of full strength, so the blur of
/// what is behind the window stays the main thing seen through the veil, and the veil is
/// thin for the same reason; `GlassContrastTests` holds the text colors to 4.5:1 on it.
public extension GlassPalette {
    static let glacierLight = GlassPalette(
        theme: .glacier,
        variant: .light,
        blurLimit: 0.75,
        glow: Glow(
            orbs: [
                Orb(color: GlassRGBA(hex: 0xA9B8FF, alpha: 0.273)),
                Orb(color: GlassRGBA(hex: 0x8FD3F2, alpha: 0.231)),
                Orb(color: GlassRGBA(hex: 0x93DDD4, alpha: 0.175)),
                Orb(color: GlassRGBA(hex: 0xC3B8F5, alpha: 0.193)),
            ],
            orbCore: 0.12,
            orbHalation: GlassRGBA(hex: 0xC4DCFF, alpha: 0.056),
            spectrum: [0x86E3EE, 0x7CC4FF, 0x8FA2FF, 0xB09CFF].map { GlassRGBA(hex: $0, alpha: 0.07) },
            arcHalation: GlassRGBA(hex: 0x9CC8FF, alpha: 0.042)
        ),
        veil: GlassRGBA(hex: 0xFFFFFF, alpha: 0.26),
        sheen: GlassRGBA(hex: 0xFFFFFF, alpha: 0.32),
        grainOpacity: 0.08,
        text: Text(
            text: GlassRGBA(hex: 0x1A2030),
            muted: GlassRGBA(hex: 0x4D576B),
            heading: GlassRGBA(hex: 0x23408F),
            link: GlassRGBA(hex: 0x0A5A8A),
            code: GlassRGBA(hex: 0x3B3F9E),
            codeBackground: GlassRGBA(hex: 0xFFFFFF, alpha: 0.55),
            frontmatter: GlassRGBA(hex: 0x0B5B63),
            frontmatterBackground: GlassRGBA(hex: 0xFFFFFF, alpha: 0.42),
            listMarker: GlassRGBA(hex: 0x2C5792),
            tsxKeyword: GlassRGBA(hex: 0x3A3FA8),
            tsxString: GlassRGBA(hex: 0x0E5F5A),
            tsxTag: GlassRGBA(hex: 0x1D43B5),
            tsxAttribute: GlassRGBA(hex: 0x0A5E77),
            tsxPunctuation: GlassRGBA(hex: 0x4D576B),
            selection: GlassRGBA(hex: 0x7FA6FF, alpha: 0.28),
            caret: GlassRGBA(hex: 0x2F5BD6)
        )
    )

    static let glacierDark = GlassPalette(
        theme: .glacier,
        variant: .dark,
        blurLimit: 0.28,
        glow: Glow(
            orbs: [
                Orb(color: GlassRGBA(hex: 0x4E6CFF, alpha: 0.217)),
                Orb(color: GlassRGBA(hex: 0x1F9BD6, alpha: 0.175)),
                Orb(color: GlassRGBA(hex: 0x1DB3A3, alpha: 0.126)),
                Orb(color: GlassRGBA(hex: 0x7A6CF2, alpha: 0.161)),
            ],
            orbCore: 0.14,
            orbHalation: GlassRGBA(hex: 0x5EA4FF, alpha: 0.042),
            spectrum: [0x4FD6E6, 0x4FA8FF, 0x6E80FF, 0x9A80FF].map { GlassRGBA(hex: $0, alpha: 0.091) },
            arcHalation: GlassRGBA(hex: 0x4F8EFF, alpha: 0.042)
        ),
        veil: GlassRGBA(hex: 0x0E1424, alpha: 0.36),
        sheen: GlassRGBA(hex: 0xFFFFFF, alpha: 0.06),
        grainOpacity: 0.09,
        text: Text(
            text: GlassRGBA(hex: 0xE8EDF7),
            muted: GlassRGBA(hex: 0xC4CCE0),
            heading: GlassRGBA(hex: 0xCFDDFF),
            link: GlassRGBA(hex: 0x93DCFF),
            code: GlassRGBA(hex: 0xCBC5FF),
            codeBackground: GlassRGBA(hex: 0x0E1424, alpha: 0.24),
            frontmatter: GlassRGBA(hex: 0x86E6EE),
            frontmatterBackground: GlassRGBA(hex: 0x0E1424, alpha: 0.18),
            listMarker: GlassRGBA(hex: 0xB1CDFF),
            tsxKeyword: GlassRGBA(hex: 0xCEC5FF),
            tsxString: GlassRGBA(hex: 0x9CEFE0),
            tsxTag: GlassRGBA(hex: 0xAFCDFF),
            tsxAttribute: GlassRGBA(hex: 0x8AE9F5),
            tsxPunctuation: GlassRGBA(hex: 0xC4CCE0),
            selection: GlassRGBA(hex: 0x5B7CF0, alpha: 0.30),
            caret: GlassRGBA(hex: 0xC9DAFF)
        )
    )

    static let duskLight = GlassPalette(
        theme: .dusk,
        variant: .light,
        blurLimit: 0.75,
        glow: Glow(
            orbs: [
                Orb(color: GlassRGBA(hex: 0xFFB59A, alpha: 0.217)),
                Orb(color: GlassRGBA(hex: 0xF3A0B5, alpha: 0.196)),
                Orb(color: GlassRGBA(hex: 0xFFD18F, alpha: 0.203)),
                Orb(color: GlassRGBA(hex: 0xDDB3CF, alpha: 0.175)),
            ],
            orbCore: 0.12,
            orbHalation: GlassRGBA(hex: 0xFF8A65, alpha: 0.049),
            spectrum: [0xFFD27A, 0xFFB27A, 0xFF928E, 0xE895B8].map { GlassRGBA(hex: $0, alpha: 0.07) },
            arcHalation: GlassRGBA(hex: 0xFF9466, alpha: 0.042)
        ),
        veil: GlassRGBA(hex: 0xFFFBF7, alpha: 0.26),
        sheen: GlassRGBA(hex: 0xFFFFFF, alpha: 0.30),
        grainOpacity: 0.09,
        text: Text(
            text: GlassRGBA(hex: 0x2A1E1C),
            muted: GlassRGBA(hex: 0x624F4A),
            heading: GlassRGBA(hex: 0x8A2E3B),
            link: GlassRGBA(hex: 0x90390D),
            code: GlassRGBA(hex: 0x7A2E6E),
            codeBackground: GlassRGBA(hex: 0xFFFFFF, alpha: 0.55),
            frontmatter: GlassRGBA(hex: 0x6B4A12),
            frontmatterBackground: GlassRGBA(hex: 0xFFFFFF, alpha: 0.42),
            listMarker: GlassRGBA(hex: 0x8C3B16),
            tsxKeyword: GlassRGBA(hex: 0x9C1F4F),
            tsxString: GlassRGBA(hex: 0x62530F),
            tsxTag: GlassRGBA(hex: 0x8A2E3B),
            tsxAttribute: GlassRGBA(hex: 0x784819),
            tsxPunctuation: GlassRGBA(hex: 0x624F4A),
            selection: GlassRGBA(hex: 0xFFA67E, alpha: 0.30),
            caret: GlassRGBA(hex: 0xC2410C)
        )
    )

    static let duskDark = GlassPalette(
        theme: .dusk,
        variant: .dark,
        blurLimit: 0.28,
        glow: Glow(
            orbs: [
                Orb(color: GlassRGBA(hex: 0xFF8C5E, alpha: 0.161)),
                Orb(color: GlassRGBA(hex: 0xE0587C, alpha: 0.147)),
                Orb(color: GlassRGBA(hex: 0xFFB54D, alpha: 0.119)),
                Orb(color: GlassRGBA(hex: 0xA65A8E, alpha: 0.14)),
            ],
            orbCore: 0.14,
            orbHalation: GlassRGBA(hex: 0xFF5A36, alpha: 0.049),
            spectrum: [0xFFC45C, 0xFF9560, 0xFF6680, 0xD8649E].map { GlassRGBA(hex: $0, alpha: 0.091) },
            arcHalation: GlassRGBA(hex: 0xFF6A3D, alpha: 0.042)
        ),
        veil: GlassRGBA(hex: 0x1A1113, alpha: 0.36),
        sheen: GlassRGBA(hex: 0xFFFFFF, alpha: 0.06),
        grainOpacity: 0.09,
        text: Text(
            text: GlassRGBA(hex: 0xF4EAE6),
            muted: GlassRGBA(hex: 0xDCCBC6),
            heading: GlassRGBA(hex: 0xFFD9C9),
            link: GlassRGBA(hex: 0xFFC48A),
            code: GlassRGBA(hex: 0xF9BEDA),
            codeBackground: GlassRGBA(hex: 0x1A1113, alpha: 0.24),
            frontmatter: GlassRGBA(hex: 0xF2D59A),
            frontmatterBackground: GlassRGBA(hex: 0x1A1113, alpha: 0.18),
            listMarker: GlassRGBA(hex: 0xFFC298),
            tsxKeyword: GlassRGBA(hex: 0xFFBDD3),
            tsxString: GlassRGBA(hex: 0xF2E0A0),
            tsxTag: GlassRGBA(hex: 0xFFC8B8),
            tsxAttribute: GlassRGBA(hex: 0xF5C79A),
            tsxPunctuation: GlassRGBA(hex: 0xDCCBC6),
            selection: GlassRGBA(hex: 0xE0705A, alpha: 0.30),
            caret: GlassRGBA(hex: 0xFFD2BE)
        )
    )

    static let frostedLight = GlassPalette(
        theme: .frosted,
        variant: .light,
        blurLimit: 0.75,
        glow: nil,
        veil: GlassRGBA(hex: 0xFFFFFF, alpha: 0.30),
        sheen: GlassRGBA(hex: 0xFFFFFF, alpha: 0.30),
        grainOpacity: 0.08,
        text: Text(
            text: GlassRGBA(hex: 0x1C1E23),
            muted: GlassRGBA(hex: 0x545862),
            heading: GlassRGBA(hex: 0x2B3445),
            link: GlassRGBA(hex: 0x1F5A85),
            code: GlassRGBA(hex: 0x5A3E66),
            codeBackground: GlassRGBA(hex: 0xFFFFFF, alpha: 0.55),
            frontmatter: GlassRGBA(hex: 0x2F5550),
            frontmatterBackground: GlassRGBA(hex: 0xFFFFFF, alpha: 0.42),
            listMarker: GlassRGBA(hex: 0x6A5440),
            tsxKeyword: GlassRGBA(hex: 0x6B3A5A),
            tsxString: GlassRGBA(hex: 0x2F5A3E),
            tsxTag: GlassRGBA(hex: 0x2B4A8A),
            tsxAttribute: GlassRGBA(hex: 0x2F5A6A),
            tsxPunctuation: GlassRGBA(hex: 0x545862),
            selection: GlassRGBA(hex: 0x9FB0CF, alpha: 0.32),
            caret: GlassRGBA(hex: 0x3A4660)
        )
    )

    static let frostedDark = GlassPalette(
        theme: .frosted,
        variant: .dark,
        blurLimit: 0.28,
        glow: nil,
        veil: GlassRGBA(hex: 0x101114, alpha: 0.42),
        sheen: GlassRGBA(hex: 0xFFFFFF, alpha: 0.05),
        grainOpacity: 0.09,
        text: Text(
            text: GlassRGBA(hex: 0xECEDF1),
            muted: GlassRGBA(hex: 0xC4C7D0),
            heading: GlassRGBA(hex: 0xE4E7EF),
            link: GlassRGBA(hex: 0xA9C8F0),
            code: GlassRGBA(hex: 0xE0C6E4),
            codeBackground: GlassRGBA(hex: 0x101114, alpha: 0.24),
            frontmatter: GlassRGBA(hex: 0xA9DCCF),
            frontmatterBackground: GlassRGBA(hex: 0x101114, alpha: 0.18),
            listMarker: GlassRGBA(hex: 0xDCCBB0),
            tsxKeyword: GlassRGBA(hex: 0xE5C3D6),
            tsxString: GlassRGBA(hex: 0xB8E0C8),
            tsxTag: GlassRGBA(hex: 0xBCCDF2),
            tsxAttribute: GlassRGBA(hex: 0xA9D6DF),
            tsxPunctuation: GlassRGBA(hex: 0xC4C7D0),
            selection: GlassRGBA(hex: 0x8E9AB8, alpha: 0.32),
            caret: GlassRGBA(hex: 0xE4E7EF)
        )
    )
}
