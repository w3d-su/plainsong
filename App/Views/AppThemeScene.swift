import SwiftUI

/// Applies the scene-level theme at a window root. Workspace and Settings are
/// separate scenes, so both use this wrapper rather than relying on a parent
/// view that one of them might not share.
struct AppThemeScene<Content: View>: View {
    @ObservedObject var preferences: PlainsongPreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var motionObserver = ASCIIFrostMotionObserver()
    private let content: Content

    init(
        preferences: PlainsongPreferences,
        @ViewBuilder content: () -> Content
    ) {
        self.preferences = preferences
        self.content = content()
    }

    var body: some View {
        content
            .background {
                if preferences.showsASCIIFrostTheme {
                    ASCIIFrostBackdrop(
                        animationsEnabled: preferences.animatesThemeBackground
                    )
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                }
            }
            .background {
                ASCIIFrostMotionWindowProbe(observer: motionObserver)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .environment(\.asciiFrostMotionEnvironment, motionObserver.environment)
            .animation(
                reduceMotion ? nil : .easeInOut(duration: 0.38),
                value: preferences.showsASCIIFrostTheme
            )
    }
}
