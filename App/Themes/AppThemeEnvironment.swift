import SwiftUI

private struct AppThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue: AppThemeDefinition = .standard
}

private struct AppThemeAnimationsEnabledEnvironmentKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var appTheme: AppThemeDefinition {
        get { self[AppThemeEnvironmentKey.self] }
        set { self[AppThemeEnvironmentKey.self] = newValue }
    }

    var appThemeAnimationsEnabled: Bool {
        get { self[AppThemeAnimationsEnabledEnvironmentKey.self] }
        set { self[AppThemeAnimationsEnabledEnvironmentKey.self] = newValue }
    }
}
