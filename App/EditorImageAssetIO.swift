import AppKit
import CryptoKit
import Darwin
import EditorKit
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKit

struct EditorImageAssetContentProof: Equatable {
    let identity: WorkspaceFileSystemIdentity
    let byteCount: Int64
    let sha256Digest: String
}

struct EditorImageAssetStableMetadata: Equatable {
    let identity: WorkspaceFileSystemIdentity
    let byteCount: Int64
    /// Modification and status-change times, in seconds and nanoseconds.
    let times: [Int]
}

struct EditorImageAssetNamespaceEntrySnapshot: Equatable {
    let identity: WorkspaceFileSystemIdentity
    let fileType: mode_t

    init(_ status: stat) {
        identity = WorkspaceFileSystemIdentity(imageStatus: status)
        fileType = status.st_mode & S_IFMT
    }
}

enum EditorImageAssetNamespaceEntryInspection {
    case present(EditorImageAssetNamespaceEntrySnapshot)
    case missing
    case indeterminate(String)
}

enum EditorImageAssetDescriptorLinkInspection {
    case linked, unlinked
    case indeterminate(String)
}

extension WorkspaceFileSystemIdentity {
    init(imageStatus status: stat) {
        self.init(device: UInt64(UInt32(bitPattern: status.st_dev)), inode: UInt64(status.st_ino))
    }
}

/// Closes its descriptor with the last reference.
final class EditorImageDescriptor: Sendable {
    let rawValue: Int32

    init(_ rawValue: Int32) {
        self.rawValue = rawValue
    }

    deinit { Darwin.close(rawValue) }
}

/// Retains ordinary directory permission checks when available, while allowing a
/// single-file grant to supply only the search access needed for document authority.
func openEditorImageAssetDirectory(
    parentDescriptor: Int32 = AT_FDCWD, path: String, noFollowAny: Bool = false
) -> Int32 {
    let flags = O_DIRECTORY | O_CLOEXEC | (noFollowAny ? O_NOFOLLOW_ANY : O_NOFOLLOW)
    let descriptor = path.withCString { Darwin.openat(parentDescriptor, $0, O_RDONLY | flags) }
    guard descriptor < 0, errno == EACCES || errno == EPERM else { return descriptor }
    return path.withCString { Darwin.openat(parentDescriptor, $0, O_SEARCH | flags) }
}

func openEditorImageAssetLeaf(directoryDescriptor: Int32, leafName: String) -> Int32 {
    leafName.withCString {
        Darwin.openat(directoryDescriptor, $0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    }
}

func synchronizeEditorImageAssetDirectory(_ descriptor: Int32) throws {
    guard Darwin.fsync(descriptor) == 0 else { throw editorImagePOSIXError() }
}

func inspectEditorImageAssetNamespaceEntry(
    directoryDescriptor: Int32, leafName: String
) -> EditorImageAssetNamespaceEntryInspection {
    var status = stat()
    guard leafName.withCString({ Darwin.fstatat(directoryDescriptor, $0, &status, AT_SYMLINK_NOFOLLOW) }) == 0 else {
        let failure = errno
        return failure == ENOENT ? .missing : .indeterminate(editorImageErrorDescription(failure))
    }
    return .present(EditorImageAssetNamespaceEntrySnapshot(status))
}

func inspectEditorImageAssetDescriptorLinks(descriptor: Int32) -> EditorImageAssetDescriptorLinkInspection {
    var status = stat()
    guard Darwin.fstat(descriptor, &status) == 0 else { return .indeterminate(editorImageErrorDescription(errno)) }
    return status.st_nlink == 0 ? .unlinked : .linked
}

func validateEditorImageNamespaceEntry(
    directoryDescriptor: Int32, leafName: String, expectedIdentity: WorkspaceFileSystemIdentity
) throws {
    guard case let .present(entry) = inspectEditorImageAssetNamespaceEntry(
        directoryDescriptor: directoryDescriptor, leafName: leafName
    ), entry.fileType == S_IFREG, entry.identity == expectedIdentity
    else { throw CocoaError(.fileReadUnknown) }
}

func editorImageAssetStableMetadata(descriptor: Int32) throws -> EditorImageAssetStableMetadata {
    var status = stat()
    guard Darwin.fstat(descriptor, &status) == 0 else { throw editorImagePOSIXError() }
    guard status.st_mode & S_IFMT == S_IFREG else { throw WorkspaceAnchoredFileSystemError.notRegularFile }
    return EditorImageAssetStableMetadata(
        identity: WorkspaceFileSystemIdentity(imageStatus: status), byteCount: Int64(status.st_size),
        times: [
            status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec,
            status.st_ctimespec.tv_sec, status.st_ctimespec.tv_nsec,
        ]
    )
}

func editorImageAssetContentProof(descriptor: Int32) throws -> EditorImageAssetContentProof {
    let before = try editorImageAssetStableMetadata(descriptor: descriptor)
    var hasher = SHA256()
    try forEachEditorImageChunk(descriptor: descriptor) { hasher.update(data: $0) }
    guard try editorImageAssetStableMetadata(descriptor: descriptor) == before else {
        throw CocoaError(.fileReadUnknown)
    }
    return EditorImageAssetContentProof(
        identity: before.identity, byteCount: before.byteCount,
        sha256Digest: hasher.finalize().map { String(format: "%02x", $0) }.joined()
    )
}

private func forEachEditorImageChunk(descriptor: Int32, _ body: (Data) throws -> Void) throws {
    guard Darwin.lseek(descriptor, 0, SEEK_SET) >= 0 else { throw editorImagePOSIXError() }
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw editorImagePOSIXError() }
        guard count > 0 else { return }
        try body(Data(buffer.prefix(count)))
    }
}

func writeEditorImageData(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(descriptor, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw editorImagePOSIXError() }
            offset += count
        }
    }
}

/// Reads an image from outside the workspace. It must hold still while it is read.
func readEditorImageFile(at fileURL: URL) throws -> Data {
    let filename = fileURL.lastPathComponent
    let path = fileURL.path(percentEncoded: false)
    guard fileURL.isFileURL, !path.utf8.contains(0) else {
        throw WorkspaceImageAssetStoreError.unsupportedImageType(filename)
    }
    try validateEditorImageFilename(filename)
    let raw = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
    guard raw >= 0 else { throw editorImagePOSIXError() }
    defer { Darwin.close(raw) }
    let before = try editorImageAssetStableMetadata(descriptor: raw)
    try validateEditorImageByteCount(before.byteCount, filename: filename)
    let allowedTypes = MarkdownImageAssetPolicy.allowedPathExtensions.compactMap { UTType(filenameExtension: $0) }
    if let contentType = try fileURL.resourceValues(forKeys: [.contentTypeKey]).contentType,
       !allowedTypes.contains(where: { contentType.conforms(to: $0) })
    { throw WorkspaceImageAssetStoreError.unsupportedImageType(filename) }
    var data = Data()
    try forEachEditorImageChunk(descriptor: raw) { chunk in
        try validateEditorImageByteCount(Int64(data.count + chunk.count), filename: filename)
        data.append(chunk)
    }
    guard try editorImageAssetStableMetadata(descriptor: raw) == before, before.byteCount == Int64(data.count) else {
        throw CocoaError(.fileReadUnknown)
    }
    return data
}

func validateEditorImageByteCount(_ byteCount: Int64, filename: String) throws {
    let maximumBytes = MarkdownImageAssetPolicy.maximumFileSizeBytes
    guard byteCount <= maximumBytes else {
        throw WorkspaceImageAssetStoreError.importedImageTooLarge(filename, maximumBytes: maximumBytes)
    }
}

func validateEditorImageFilename(_ filename: String) throws {
    let leaf = URL(fileURLWithPath: filename).lastPathComponent
    guard !filename.utf8.contains(0), !leaf.isEmpty, leaf != ".",
          MarkdownImageAssetPolicy.isAllowedPathExtension((leaf as NSString).pathExtension)
    else { throw WorkspaceImageAssetStoreError.unsupportedImageType(filename) }
}

func editorImageAssetFolderComponents(_ path: String) throws -> [String] {
    let components = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }.map(String.init)
    guard !path.hasPrefix("/"), !path.utf8.contains(0), !components.isEmpty, !components.contains("..") else {
        throw WorkspaceImageAssetStoreError.assetFolderEscapesWorkspace(path)
    }
    return components
}

func uniqueEditorImageFilename(_ filename: String, index: Int) -> String {
    guard index > 0 else { return filename }
    let name = filename as NSString
    return name.pathExtension.isEmpty
        ? "\(filename)-\(index)" : "\(name.deletingPathExtension)-\(index).\(name.pathExtension)"
}

func editorImageRelativePath(from directoryComponents: [String], to fileComponents: [String]) -> String {
    let shared = zip(directoryComponents, fileComponents).prefix { $0.utf8.elementsEqual($1.utf8) }.count
    return (Array(repeating: "..", count: directoryComponents.count - shared) + Array(fileComponents.dropFirst(shared)))
        .joined(separator: "/")
}

func secureEditorImageRename(parentDescriptor: Int32, from source: String, to destination: String) -> Int32 {
    source.withCString { source in
        destination.withCString { destination in
            Darwin.renameatx_np(
                parentDescriptor, source, parentDescriptor, destination, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)
            )
        }
    }
}

func editorImagePOSIXError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}

func editorImageErrorDescription(_ code: Int32) -> String {
    String(cString: Darwin.strerror(code))
}

enum EditorImagePasteError: LocalizedError {
    case cannotConvertTIFF, documentChanged

    var errorDescription: String? {
        switch self {
        case .cannotConvertTIFF: "The TIFF image on the clipboard could not be converted to PNG."
        case .documentChanged: "The document changed while preparing the image. Paste again at the current selection."
        }
    }
}

func editorImagePNG(fromTIFF data: Data) throws -> Data {
    guard let firstPage = NSBitmapImageRep(data: data),
          let png = firstPage.representation(using: .png, properties: [:])
    else { throw EditorImagePasteError.cannotConvertTIFF }
    return png
}

enum WorkspaceImageThumbnailRefreshPaths {
    static func changedRasterPaths(
        from previousSnapshot: WorkspaceFileSnapshot, to currentSnapshot: WorkspaceFileSnapshot
    ) -> [String] {
        let prev = Dictionary(previousSnapshot.entries.map { ($0.relativePath, $0) }) { $1 }
        let curr = Dictionary(currentSnapshot.entries.map { ($0.relativePath, $0) }) { $1 }
        return Set(prev.keys).union(curr.keys).filter { path in
            prev[path] != curr[path]
                && MarkdownImageAssetPolicy.isAllowedPathExtension((path as NSString).pathExtension)
                && (prev[path]?.kind == .image || curr[path]?.kind == .image)
        }.sorted()
    }
}

// MARK: - Preserved locations

/// Where the entry `fallbackIdentity` names is now. That identity was captured before this lookup and
/// is never replaced by the leaf's current occupant, which may be a later racer's file.
func editorImageAssetPreservedLocationForNamespaceEntry(
    directoryDescriptor: Int32, leafName: String, fallbackIdentity: WorkspaceFileSystemIdentity?
) -> EditorImageAssetPreservedLocation {
    let raw = openEditorImageAssetLeaf(directoryDescriptor: directoryDescriptor, leafName: leafName)
    let descriptor = raw >= 0 ? EditorImageDescriptor(raw) : nil
    let opened = descriptor.map { editorImageAssetPreservedLocation(descriptor: $0.rawValue, leafNameHint: leafName) }
    if let opened, let fallbackIdentity, opened.identity != fallbackIdentity {
        return .init(currentPath: nil, identity: fallbackIdentity, leafNameHint: leafName)
    }
    if let opened, opened.currentPath != nil { return opened }
    let identity = fallbackIdentity ?? opened?.identity
        ?? editorImageAssetEntryIdentity(directoryDescriptor: directoryDescriptor, leafName: leafName)
    return .init(
        currentPath: identity.flatMap {
            editorImageAssetVerifiedEntryPath(
                directoryDescriptor: directoryDescriptor, leafName: leafName, expectedIdentity: $0
            )
        },
        identity: identity, leafNameHint: leafName
    )
}

func editorImageAssetPreservedLocation(
    descriptor: Int32, leafNameHint: String
) -> EditorImageAssetPreservedLocation {
    var status = stat()
    let identity = Darwin.fstat(descriptor, &status) == 0 ? WorkspaceFileSystemIdentity(imageStatus: status) : nil
    return .init(
        currentPath: identity.flatMap { editorImageAssetVerifiedPath(descriptor: descriptor, expectedIdentity: $0) },
        identity: identity, leafNameHint: leafNameHint
    )
}

private func editorImageAssetEntryIdentity(
    directoryDescriptor: Int32, leafName: String
) -> WorkspaceFileSystemIdentity? {
    guard case let .present(entry) = inspectEditorImageAssetNamespaceEntry(
        directoryDescriptor: directoryDescriptor, leafName: leafName
    ) else { return nil }
    return entry.identity
}

/// For an entry that cannot be opened, such as a symlink: the directory's own path plus the leaf.
private func editorImageAssetVerifiedEntryPath(
    directoryDescriptor: Int32, leafName: String, expectedIdentity: WorkspaceFileSystemIdentity
) -> String? {
    guard let directoryPath = editorImageAssetPreservedLocation(
        descriptor: directoryDescriptor, leafNameHint: leafName
    ).currentPath else { return nil }
    let raw = openEditorImageAssetDirectory(path: directoryPath, noFollowAny: true)
    guard raw >= 0 else { return nil }
    defer { Darwin.close(raw) }
    guard editorImageAssetEntryIdentity(directoryDescriptor: raw, leafName: leafName) == expectedIdentity else {
        return nil
    }
    return URL(fileURLWithPath: directoryPath, isDirectory: true)
        .appendingPathComponent(leafName, isDirectory: false).path(percentEncoded: false)
}

/// The kernel's path for an open vnode, only while that path still opens the same file.
private func editorImageAssetVerifiedPath(
    descriptor: Int32, expectedIdentity: WorkspaceFileSystemIdentity
) -> String? {
    var information = vnode_fdinfowithpath()
    let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
    guard Darwin.proc_pidfdinfo(
        Darwin.getpid(), descriptor, PROC_PIDFDVNODEPATHINFO, &information, size
    ) == size else { return nil }
    let path = withUnsafePointer(to: &information.pvip.vip_path) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
    }
    guard path.hasPrefix("/") else { return nil }
    let raw = path.withCString { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK) }
    guard raw >= 0 else { return nil }
    defer { Darwin.close(raw) }
    var status = stat()
    guard Darwin.fstat(raw, &status) == 0, WorkspaceFileSystemIdentity(imageStatus: status) == expectedIdentity else {
        return nil
    }
    return path
}
