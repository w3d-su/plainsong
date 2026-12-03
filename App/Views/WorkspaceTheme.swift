import SwiftUI

enum WorkspaceTheme: String, CaseIterable {
    case native
    case phosphorTide

    var title: String {
        switch self {
        case .native: "Native"
        case .phosphorTide: "Phosphor Tide"
        }
    }
}

extension EnvironmentValues {
    @Entry var workspaceTheme: WorkspaceTheme = .native
    @Entry var animatesTide = true
}

struct WorkspaceThemeScope: ViewModifier {
    @ObservedObject var preferences: PlainsongPreferences

    func body(content: Content) -> some View {
        content
            .environment(\.workspaceTheme, preferences.workspaceTheme)
            .environment(\.animatesTide, preferences.animatesTide)
    }
}

struct TidePalette {
    let water: Color
    let sky: Color
    let foam: Color
    let moon: Color

    init(_ scheme: ColorScheme) {
        if scheme == .dark {
            water = Color(red: 0.035, green: 0.15, blue: 0.18)
            sky = Color(red: 0.16, green: 0.15, blue: 0.29)
            foam = Color(red: 0.48, green: 0.94, blue: 0.85)
            moon = Color(red: 0.80, green: 0.74, blue: 0.99)
        } else {
            water = Color(red: 0.79, green: 0.93, blue: 0.90)
            sky = Color(red: 0.89, green: 0.88, blue: 0.98)
            foam = Color(red: 0.07, green: 0.39, blue: 0.40)
            moon = Color(red: 0.37, green: 0.31, blue: 0.57)
        }
    }
}

struct WorkspaceGlass: View {
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if theme == .phosphorTide {
            let palette = TidePalette(scheme)
            ZStack {
                if reduceTransparency || contrast == .increased {
                    palette.water
                } else {
                    Rectangle().fill(.thinMaterial)
                    LinearGradient(
                        colors: [palette.water.opacity(0.73), palette.sky.opacity(0.62)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
