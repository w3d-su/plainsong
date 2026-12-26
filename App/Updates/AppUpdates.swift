import Combine
import Foundation
import Sparkle
import SwiftUI

enum UpdateChannelPolicy {
    static func allowedChannels(receivesBetaUpdates: Bool) -> Set<String> {
        receivesBetaUpdates ? ["beta"] : []
    }
}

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
    func startUpdater()
    func checkForUpdates()
    func allowedChannels() -> Set<String>
}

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

struct CheckForUpdatesButton: View {
    @ObservedObject var model: CheckForUpdatesModel

    var body: some View {
        Button("Check for Updates…", action: model.checkForUpdates)
            .disabled(!model.canCheckForUpdates)
    }
}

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
        set { defaults.set(newValue, forKey: Self.defaultsKey); betaUpdates.send(newValue) }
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

    static func feedURLString(in bundle: Bundle) -> String {
        bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
    }

    func feedURLString(for _: SPUUpdater) -> String? {
        Self.feedURLString(in: .main)
    }
}

@MainActor
final class SparkleUpdateClient: UpdateClient {
    private(set) static var constructedCount = 0
    private let controller: SPUStandardUpdaterController
    private let channels: PlainsongUpdateChannelDelegate
    private let updater: SPUUpdater

    init(defaults: UserDefaults = .standard) {
        let channels = PlainsongUpdateChannelDelegate(defaults: defaults)
        self.channels = channels
        controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: channels, userDriverDelegate: nil
        )
        updater = controller.updater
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

    func startUpdater() {
        controller.startUpdater()
    }

    func checkForUpdates() {
        updater.checkForUpdates()
    }

    func allowedChannels() -> Set<String> {
        channels.allowedChannels()
    }
}
