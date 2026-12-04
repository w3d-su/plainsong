import AppKit
import Combine

/// The appearance Plainsong asks AppKit for: the macOS setting, or always light or dark.
///
/// It is applied app-wide through `NSApp.appearance`, so windows, Settings, the editor's
/// dynamic colors, and the preview's `prefers-color-scheme` all follow it (project-reference.md §11).
enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String {
        rawValue
    }

    var displayName: String {
        switch self {
        case .system:
            "System"
        case .light:
            "Light"
        case .dark:
            "Dark"
        }
    }

    /// Nil leaves AppKit on the macOS appearance.
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system:
            nil
        case .light:
            .aqua
        case .dark:
            .darkAqua
        }
    }
}

/// Keeps `NSApp.appearance` equal to the `appAppearance` preference.
@MainActor
final class AppAppearanceController {
    static let shared = AppAppearanceController()

    private let applyAppearance: @MainActor (NSAppearance?) -> Void
    private weak var preferences: PlainsongPreferences?
    private var subscription: AnyCancellable?

    init(
        applyAppearance: @escaping @MainActor (NSAppearance?) -> Void = { appearance in
            NSApp?.appearance = appearance
        }
    ) {
        self.applyAppearance = applyAppearance
    }

    /// Applies the current value at once and every later change.
    func bind(to preferences: PlainsongPreferences) {
        self.preferences = preferences
        subscription = preferences.$appAppearance
            .removeDuplicates()
            .sink { [weak self] appearance in
                self?.apply(appearance)
            }
    }

    /// The scene's `init` can bind before AppKit creates `NSApp`; launch applies again.
    func applyCurrentAppearance() {
        guard let preferences else { return }
        apply(preferences.appAppearance)
    }

    private func apply(_ appearance: AppAppearance) {
        applyAppearance(appearance.appearanceName.flatMap(NSAppearance.init(named:)))
    }
}
