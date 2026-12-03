import AppKit

extension FrostGlassBackdropNSView {
    func observeEnvironmentChanges() {
        observeWorkspaceChanges()
        observeProcessChanges()
        observeOcclusionChanges()
    }

    func observeWorkspaceChanges() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        addObservationToken(workspaceCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.recomputePauseState() }
        }, center: workspaceCenter)
    }

    func observeProcessChanges() {
        let processCenter = NotificationCenter.default
        addObservationToken(processCenter.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] (_: Notification) in
            Task { @MainActor [weak self] in self?.recomputePauseState() }
        }, center: processCenter)
        addObservationToken(processCenter.addObserver(
            forName: Notification.Name("NSProcessInfoPowerStateDidChange"),
            object: nil,
            queue: .main
        ) { [weak self] (_: Notification) in
            Task { @MainActor [weak self] in self?.recomputePauseState() }
        }, center: processCenter)
    }

    func observeOcclusionChanges() {
        let defaultCenter = NotificationCenter.default
        addObservationToken(defaultCenter.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.recomputePauseState() }
        }, center: defaultCenter)
    }
}
