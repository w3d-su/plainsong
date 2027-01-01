import Combine
import Foundation
import Sparkle
import SwiftUI

/// Sparkle channel set for Settings › General › Receive beta updates.
/// An empty set is the default channel only; `beta` is opt-in.
enum UpdateChannelPolicy {
    static func allowedChannels(receivesBetaUpdates: Bool) -> Set<String> {
        receivesBetaUpdates ? ["beta"] : []
    }
}

/// `PLAINSONG_UPDATES_ENABLED` from the built Info.plist.
/// Missing or unrecognized values stay disabled, so a packaging mistake cannot
/// turn updates on.
enum PlainsongUpdateConfiguration {
    static let enabledKey = "PLAINSONG_UPDATES_ENABLED"

    static func isEnabled(in bundle: Bundle) -> Bool {
        isEnabled(infoValue: bundle.object(forInfoDictionaryKey: enabledKey))
    }

    static func isEnabled(infoValue: Any?) -> Bool {
        switch infoValue {
        case let value as Bool: value
        case let value as String:
            ["yes", "true", "1"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        case let value as NSNumber: value.boolValue
        default: false
        }
    }
}

/// Updater surface the Settings toggles and the Check for Updates menu bind to.
/// Production uses Sparkle; tests use a stand-in that never opens a connection.
@MainActor
protocol UpdateClient: AnyObject {
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var receivesBetaUpdates: Bool { get set }
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdatesPublisher: AnyPublisher<Bool, Never> { get }
    var automaticallyDownloadsUpdatesPublisher: AnyPublisher<Bool, Never> { get }
    var receivesBetaUpdatesPublisher: AnyPublisher<Bool, Never> { get }
    var canCheckForUpdatesPublisher: AnyPublisher<Bool, Never> { get }
    /// Starts scheduled checks and, on the second launch, the permission prompt.
    func startUpdater()
    func checkForUpdates()
    func allowedChannels() -> Set<String>
}

/// Settings › General bindings. Writes go to the client; published values follow
/// the client, including changes Sparkle makes from its own permission prompt.
@MainActor
final class UpdateSettingsModel: ObservableObject {
    @Published private(set) var automaticallyChecksForUpdates: Bool
    @Published private(set) var automaticallyDownloadsUpdates: Bool
    @Published private(set) var receivesBetaUpdates: Bool

    private let client: any UpdateClient
    private var cancellables: Set<AnyCancellable> = []

    init(client: any UpdateClient) {
        self.client = client
        automaticallyChecksForUpdates = client.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = client.automaticallyDownloadsUpdates
        receivesBetaUpdates = client.receivesBetaUpdates
        client.automaticallyChecksForUpdatesPublisher
            .sink { [weak self] in self?.automaticallyChecksForUpdates = $0 }.store(in: &cancellables)
        client.automaticallyDownloadsUpdatesPublisher
            .sink { [weak self] in self?.automaticallyDownloadsUpdates = $0 }.store(in: &cancellables)
        client.receivesBetaUpdatesPublisher
            .sink { [weak self] in self?.receivesBetaUpdates = $0 }.store(in: &cancellables)
    }

    func setAutomaticallyChecksForUpdates(_ isOn: Bool) {
        client.automaticallyChecksForUpdates = isOn
        if !isOn { client.automaticallyDownloadsUpdates = false }
    }

    func setAutomaticallyDownloadsUpdates(_ isOn: Bool) {
        guard client.automaticallyChecksForUpdates else { return }
        client.automaticallyDownloadsUpdates = isOn
    }

    func setReceivesBetaUpdates(_ isOn: Bool) {
        client.receivesBetaUpdates = isOn
    }

    var allowedChannels: Set<String> {
        client.allowedChannels()
    }
}

/// Menu enablement for Plainsong › Check for Updates…. Mirrors Sparkle's SwiftUI
/// sample: the item is disabled unless `canCheckForUpdates` is true.
@MainActor
final class CheckForUpdatesModel: ObservableObject {
    @Published private(set) var canCheckForUpdates: Bool
    private let client: any UpdateClient
    private var cancellable: AnyCancellable?

    init(client: any UpdateClient) {
        self.client = client
        canCheckForUpdates = client.canCheckForUpdates
        cancellable = client.canCheckForUpdatesPublisher.sink { [weak self] in self?.canCheckForUpdates = $0 }
    }

    func checkForUpdates() {
        client.checkForUpdates()
    }
}

/// Plainsong › Check for Updates…, placed after About. Hidden entirely when
/// updates are disabled; when shown, enablement follows `canCheckForUpdates`.
struct CheckForUpdatesButton: View {
    @ObservedObject var model: CheckForUpdatesModel

    var body: some View {
        Button("Check for Updates…", action: model.checkForUpdates)
            .disabled(!model.canCheckForUpdates)
    }
}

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
        updatesEnabled: Bool, makeClient: () -> any UpdateClient = { SparkleUpdateClient() }
    ) -> AppUpdateCenter {
        AppUpdateCenter(client: updatesEnabled ? makeClient() : nil)
    }

    static func make(
        bundle: Bundle = .main, makeClient: () -> any UpdateClient = { SparkleUpdateClient() }
    ) -> AppUpdateCenter {
        make(updatesEnabled: PlainsongUpdateConfiguration.isEnabled(in: bundle), makeClient: makeClient)
    }
}

/// Keeps the beta-channel choice and answers Sparkle's `allowedChannels(for:)`.
/// Held strongly by `SparkleUpdateClient` because Sparkle keeps the delegate weakly.
final class PlainsongUpdateChannelDelegate: NSObject, SPUUpdaterDelegate {
    static let defaultsKey = "PlainsongReceivesBetaUpdates"
    private let defaults: UserDefaults
    private let betaUpdates: CurrentValueSubject<Bool, Never>

    init(defaults: UserDefaults) {
        self.defaults = defaults
        betaUpdates = CurrentValueSubject(defaults.bool(forKey: Self.defaultsKey))
        super.init()
    }

    var receivesBetaUpdates: Bool {
        get { betaUpdates.value }
        set {
            defaults.set(newValue, forKey: Self.defaultsKey)
            betaUpdates.send(newValue)
        }
    }

    var receivesBetaUpdatesPublisher: AnyPublisher<Bool, Never> {
        betaUpdates.eraseToAnyPublisher()
    }

    func allowedChannels() -> Set<String> {
        UpdateChannelPolicy
            .allowedChannels(receivesBetaUpdates: receivesBetaUpdates)
    }

    func allowedChannels(for _: SPUUpdater) -> Set<String> {
        allowedChannels()
    }

    /// Bundle `SUFeedURL`. Sparkle 2.10.0 treats a nil delegate result as "fall
    /// back to user defaults" (`-[SPUUpdater retrieveFeedURL:]`). An empty string
    /// does not fall back, so a missing key stays empty instead of becoming a
    /// `defaults write` override.
    static func feedURLString(in bundle: Bundle) -> String {
        bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
    }

    func feedURLString(for _: SPUUpdater) -> String? {
        Self.feedURLString(in: .main)
    }
}

/// The only type that constructs `SPUStandardUpdaterController`. Callers must not
/// create it when `PLAINSONG_UPDATES_ENABLED` is NO.
@MainActor
final class SparkleUpdateClient: UpdateClient {
    /// Incremented when the controller is constructed. Construction does not start the
    /// updater, and `startUpdater` can still fail afterwards; this is not a scheduled check.
    private(set) static var constructedCount = 0

    #if PLAINSONG_UPDATE_VALIDATION
        private weak static var validationClient: SparkleUpdateClient?
        static var validationCheckInProgress: Bool {
            validationClient?.updater.sessionInProgress == true
        }
    #endif

    private let controller: SPUStandardUpdaterController
    private let channels: PlainsongUpdateChannelDelegate
    private let updater: SPUUpdater

    init(defaults: UserDefaults = .standard) {
        let channels = PlainsongUpdateChannelDelegate(defaults: defaults)
        self.channels = channels
        // Not started here: `startUpdater()` runs after the first workspace window
        // attaches (`AppUpdateCenter.startUpdaterAfterFirstWorkspaceWindow`).
        controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: channels, userDriverDelegate: nil
        )
        updater = controller.updater
        // Remove a legacy `defaults write … SUFeedURL` before a later cycle.
        // The delegate already overrides it for this start.
        _ = updater.clearFeedURLFromUserDefaults()
        Self.constructedCount += 1
    }

    var automaticallyChecksForUpdates: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }

    var receivesBetaUpdates: Bool {
        get { channels.receivesBetaUpdates }
        set { channels.receivesBetaUpdates = newValue }
    }

    var canCheckForUpdates: Bool {
        updater.canCheckForUpdates
    }

    var automaticallyChecksForUpdatesPublisher: AnyPublisher<Bool, Never> {
        updater.publisher(for: \.automaticallyChecksForUpdates).eraseToAnyPublisher()
    }

    var automaticallyDownloadsUpdatesPublisher: AnyPublisher<Bool, Never> {
        updater.publisher(for: \.automaticallyDownloadsUpdates).eraseToAnyPublisher()
    }

    var receivesBetaUpdatesPublisher: AnyPublisher<Bool, Never> {
        channels.receivesBetaUpdatesPublisher
    }

    var canCheckForUpdatesPublisher: AnyPublisher<Bool, Never> {
        updater.publisher(for: \.canCheckForUpdates).eraseToAnyPublisher()
    }

    /// Starts Sparkle's update cycle: the second-launch permission prompt (U-D3) or the
    /// scheduled checks. Call it once (`AppUpdateCenter` does): after a failed start Sparkle
    /// does not ignore a second call, and each failure shows a modal alert.
    func startUpdater() {
        controller.startUpdater()
        #if PLAINSONG_UPDATE_VALIDATION
            if AppState.isRunningUnderXCTest,
               let run = ProcessInfo.processInfo.environment["PLAINSONG_UPDATE_RUN"],
               Bundle.main.bundleIdentifier == "app.plainsong.editor.updategate-\(run)",
               let feed = URL(string: PlainsongUpdateChannelDelegate.feedURLString(in: .main)),
               feed.scheme == "http", feed.host == "localhost", feed.path == "/\(run)/appcast.xml",
               updater.automaticallyChecksForUpdates, !updater.automaticallyDownloadsUpdates
            {
                Self.validationClient = self
                updater.httpHeaders = ["X-Plainsong-Host": String(ProcessInfo.processInfo.processIdentifier)]
                updater.checkForUpdatesInBackground()
            }
        #endif
    }

    func checkForUpdates() {
        updater.checkForUpdates()
    }

    func allowedChannels() -> Set<String> {
        channels.allowedChannels()
    }
}
