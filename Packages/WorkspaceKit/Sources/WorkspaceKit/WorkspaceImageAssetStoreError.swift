import Foundation

public enum WorkspaceImageAssetStoreError: LocalizedError, Equatable, Sendable {
    case currentFileOutsideWorkspace(URL)
    case assetFolderEscapesWorkspace(String), unsupportedImageType(String), couldNotCreateAssetFile(String)
    case importedImageTooLarge(String, maximumBytes: Int64)

    public var errorDescription: String? {
        switch self {
        case let .currentFileOutsideWorkspace(url): return "\(url.lastPathComponent) is outside the open workspace."
        case let .assetFolderEscapesWorkspace(path): return "The asset folder path \(path) escapes the open workspace."
        case let .unsupportedImageType(name):
            return "\(name) is not a supported image type. Use PNG, JPEG, GIF, or WebP."
        case let .importedImageTooLarge(name, maxBytes):
            let limit = maxBytes % 1_048_576 == 0 ? "\(maxBytes / 1_048_576) MiB" : "\(maxBytes) byte"
            return "\(name) is larger than the \(limit) image import limit."
        case let .couldNotCreateAssetFile(name): return "Could not create \(name) in the asset folder."
        }
    }
}
