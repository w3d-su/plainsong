import Foundation

extension AppState {
    nonisolated static func exportAppPrivateRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory()
    ) -> URL? {
        guard let containerID = environment["APP_SANDBOX_CONTAINER_ID"], !containerID.isEmpty else { return nil }
        let components = homeDirectory.split(separator: "/", omittingEmptySubsequences: true)
        let suffix = ["Library", "Containers", containerID, "Data"]
        guard homeDirectory.hasPrefix("/"), components.count > suffix.count,
              zip(components.suffix(suffix.count), suffix).allSatisfy({ $0.utf8.elementsEqual($1.utf8) })
        else { return nil }
        return URL(fileURLWithPath: homeDirectory, isDirectory: true)
    }
}
