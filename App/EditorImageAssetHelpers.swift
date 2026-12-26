import AppKit
import Darwin
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKit

enum WorkspaceImageThumbnailRefreshPaths {
    static func changedRasterPaths(
        from previousSnapshot: WorkspaceFileSnapshot,
        to currentSnapshot: WorkspaceFileSnapshot
    ) -> [String] {
        let previousEntries = entriesByPath(previousSnapshot)
        let currentEntries = entriesByPath(currentSnapshot)
        return Set(previousEntries.keys)
            .union(currentEntries.keys)
            .filter { path in
                guard previousEntries[path] != currentEntries[path],
                      MarkdownImageAssetPolicy.isAllowedPathExtension((path as NSString).pathExtension)
                else {
                    return false
                }
                return previousEntries[path]?.kind == .image || currentEntries[path]?.kind == .image
            }
            .sorted()
    }

    private static func entriesByPath(
        _ snapshot: WorkspaceFileSnapshot
    ) -> [String: WorkspaceFileSnapshot.Entry] {
        snapshot.entries.reduce(into: [:]) { entries, entry in
            entries[entry.relativePath] = entry
        }
    }
}

func validateEditorImageFilename(_ filename: String) throws {
    let leafName = URL(fileURLWithPath: filename).lastPathComponent
    guard !filename.utf8.contains(0),
          !leafName.isEmpty,
          leafName != ".",
          MarkdownImageAssetPolicy.isAllowedPathExtension((leafName as NSString).pathExtension)
    else {
        throw WorkspaceImageAssetStoreError.unsupportedImageType(filename)
    }
}

func editorImageAssetFolderComponents(_ path: String) throws -> [String] {
    guard !path.hasPrefix("/"), !path.utf8.contains(0) else {
        throw WorkspaceImageAssetStoreError.assetFolderEscapesWorkspace(path)
    }
    var components: [String] = []
    for component in path.split(separator: "/", omittingEmptySubsequences: true) {
        switch component {
        case ".": continue
        case "..": throw WorkspaceImageAssetStoreError.assetFolderEscapesWorkspace(path)
        default: components.append(String(component))
        }
    }
    guard !components.isEmpty else {
        throw WorkspaceImageAssetStoreError.assetFolderEscapesWorkspace(path)
    }
    return components
}

func editorImageRelativePath(
    from directoryComponents: [String],
    to fileComponents: [String]
) -> String {
    let sharedCount = zip(directoryComponents, fileComponents).prefix {
        $0.utf8.elementsEqual($1.utf8)
    }.count
    return (
        Array(repeating: "..", count: directoryComponents.count - sharedCount) +
            Array(fileComponents.dropFirst(sharedCount))
    ).joined(separator: "/")
}

func readExternalImageFile(at fileURL: URL) throws -> Data {
    guard fileURL.isFileURL,
          !fileURL.path(percentEncoded: false).utf8.contains(0)
    else {
        throw WorkspaceImageAssetStoreError.unsupportedImageType(fileURL.lastPathComponent)
    }
    try validateEditorImageFilename(fileURL.lastPathComponent)
    let allowedTypes = MarkdownImageAssetPolicy.allowedPathExtensions.compactMap {
        UTType(filenameExtension: $0)
    }
    if let contentType = try fileURL.resourceValues(forKeys: [.contentTypeKey]).contentType,
       !allowedTypes.contains(where: { contentType.conforms(to: $0) })
    {
        throw WorkspaceImageAssetStoreError.unsupportedImageType(fileURL.lastPathComponent)
    }
    let descriptor = Darwin.open(
        fileURL.path(percentEncoded: false),
        O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK
    )
    guard descriptor >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    defer { Darwin.close(descriptor) }
    var status = stat()
    guard Darwin.fstat(descriptor, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
        throw WorkspaceAnchoredFileSystemError.notRegularFile
    }
    guard Int64(status.st_size) <= MarkdownImageAssetPolicy.maximumFileSizeBytes else {
        throw WorkspaceImageAssetStoreError.importedImageTooLarge(
            fileURL.lastPathComponent,
            maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
        )
    }
    var data = Data()
    data.reserveCapacity(Int(status.st_size))
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let count = buffer.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress, $0.count)
        }
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard count > 0 else { break }
        guard Int64(data.count + count) <= MarkdownImageAssetPolicy.maximumFileSizeBytes else {
            throw WorkspaceImageAssetStoreError.importedImageTooLarge(
                fileURL.lastPathComponent,
                maximumBytes: MarkdownImageAssetPolicy.maximumFileSizeBytes
            )
        }
        data.append(contentsOf: buffer.prefix(count))
    }
    return data
}

func editorImagePNG(fromTIFF data: Data) throws -> Data {
    guard let firstPage = NSBitmapImageRep(data: data),
          let png = firstPage.representation(using: .png, properties: [:])
    else {
        throw EditorImagePasteError.cannotConvertTIFF
    }
    return png
}
