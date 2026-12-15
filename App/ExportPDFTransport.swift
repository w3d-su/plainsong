import Foundation
import MarkdownCore
import PreviewKit

struct ExportPDFRequest: Codable, Sendable {
    let text: String
    let version: Int
    let fileKind: FileKind
    let fileURL: URL?
    let workspaceRootURL: URL?
    let theme: String
    let lineBreaks: PreviewLineBreaks

    var assetAccess: PreviewAssetAccessContext? {
        PreviewController.exportAssetAccess(fileURL: fileURL, workspaceRootURL: workspaceRootURL)
    }
}

struct ExportPDFArtifact: Sendable {
    let data: Data
    let omittedImageCount: Int
    let shrunkPages: [ExportPDFShrunkPage]
    let timing: PreviewRenderTiming?
}

enum ExportPDFMessage: Codable, Sendable {
    case asset(URL)
    case ready(bytes: Int, omissions: Int, shrunkPages: [ExportPDFShrunkPage], timing: PreviewRenderTiming?)
    case renderFailed(String)
    case captureFailed(ExportPDFCaptureError)
}

struct ExportPDFAsset: Codable, Sendable {
    let data: Data?
}

struct ExportPDFTransport: Sendable {
    let input: FileHandle
    let output: FileHandle

    func send(_ message: some Encodable) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(message)
        var count = UInt64(bytes.count).bigEndian
        try withUnsafeBytes(of: &count) { try output.write(contentsOf: $0) }
        try output.write(contentsOf: bytes)
    }

    func receive<Message: Decodable>(_ type: Message.Type) throws -> Message {
        let header = try read(MemoryLayout<UInt64>.size)
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard let count = Int(exactly: length), count > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return try PropertyListDecoder().decode(type, from: read(count))
    }

    func read(_ count: Int) throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            guard let chunk = try input.read(upToCount: min(64 * 1024, count - buffer.count)), !chunk.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            buffer.append(chunk)
        }
        return buffer
    }
}
