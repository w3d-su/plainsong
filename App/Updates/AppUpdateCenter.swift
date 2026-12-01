import Foundation

/// Decides whether this process is allowed to construct Sparkle.
/// The default build setting is NO: no controller, no scheduler, no feed request.
@MainActor
final class AppUpdateCenter: ObservableObject {
    let isEnabled: Bool
    let settingsModel: UpdateSettingsModel?
    let checkForUpdatesModel: CheckForUpdatesModel?
    private let client: (any UpdateClient)?
    private var hasScheduledStart = false

    private init(client: (any UpdateClient)?) {
        self.client = client
        if let client {
            isEnabled = true
            settingsModel = UpdateSettingsModel(client: client)
            checkForUpdatesModel = CheckForUpdatesModel(client: client)
        } else {
            isEnabled = false
            settingsModel = nil
            checkForUpdatesModel = nil
        }
    }

    /// Starts the updater once a workspace window has attached. Sparkle's second-launch
    /// prompt is a window; shown before SwiftUI opens the launch scene, it stopped that
    /// scene from opening, and the app had no workspace window until a reopen event
    /// (`docs/auto-update-plan.md` §6). Only the first call schedules the start: Sparkle
    /// ignores a repeated start only after one succeeded, and every failed start shows its
    /// own modal alert. Nothing starts while updates are off.
    func startUpdaterAfterFirstWorkspaceWindow() {
        guard let client, !hasScheduledStart else { return }
        hasScheduledStart = true
        WorkspaceSceneReopener.shared.afterFirstWorkspaceWindow { [weak client] in
            client?.startUpdater()
        }
    }

    static func make(
        updatesEnabled: Bool,
        makeClient: () -> any UpdateClient = { SparkleUpdateClient() }
    ) -> AppUpdateCenter {
        guard updatesEnabled else {
            return AppUpdateCenter(client: nil)
        }
        return AppUpdateCenter(client: makeClient())
    }

    static func make(
        bundle: Bundle = .main,
        makeClient: () -> any UpdateClient = { SparkleUpdateClient() }
    ) -> AppUpdateCenter {
        make(
            updatesEnabled: PlainsongUpdateConfiguration.isEnabled(in: bundle),
            makeClient: makeClient
        )
    }
}
