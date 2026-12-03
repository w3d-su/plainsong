import CryptoKit
import Foundation

public struct WorkspacePreparedMarkdownSave: Sendable {
    let bytes: Data
    let digest: String
    let previous: WorkspaceSavedText?

    public init(text: String, previousText: String?) {
        bytes = Data(text.utf8)
        digest = WorkspaceAnchoredFileSystem.sha256Digest(bytes)
        previous = previousText.map(WorkspaceSavedText.init)
    }
}

struct WorkspaceSavedText: Sendable {
    private let text: String
    let sha256Digest: String

    init(_ text: String) {
        var contiguous = text
        sha256Digest = contiguous.withUTF8 { bytes in
            var hasher = SHA256()
            hasher.update(bufferPointer: UnsafeRawBufferPointer(bytes))
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        self.text = contiguous
    }

    func matches(descriptor: Int32) throws -> Bool {
        var contiguous = text
        return try contiguous.withUTF8 { bytes in
            try WorkspaceAnchoredFileSystem.fileContentsMatch(
                descriptor: descriptor,
                expected: UnsafeRawBufferPointer(bytes)
            )
        }
    }
}

extension WorkspaceAnchoredFileSystem {
    enum OriginalContent {
        case digest(String)
        case text(WorkspaceSavedText)

        func matches(descriptor: Int32) throws -> Bool {
            switch self {
            case let .digest(expected):
                try WorkspaceAnchoredFileSystem.sha256Digest(descriptor: descriptor) == expected
            case let .text(saved):
                try saved.matches(descriptor: descriptor)
            }
        }
    }
}
