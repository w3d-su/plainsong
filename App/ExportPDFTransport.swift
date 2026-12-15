import Foundation
import MarkdownCore
import PreviewKit

/// The editor receives only small control messages. The other direction carries
/// the source (binary plists may encode it as UTF-16) or one 10 MiB raster plus metadata.
protocol ExportPDFFrame: Codable, Sendable {
    static var maximumFrameBytes: Int { get }
}

struct ExportPDFRequest: ExportPDFFrame {
    static let maximumFrameBytes = 129 * 1024 * 1024

    let text: String
    let version: Int
    let fileKind: FileKind
    let fileURL: URL?
    let assets: PreviewAssetContext
    let theme: String
    let lineBreaks: PreviewLineBreaks
}

struct ExportPDFArtifact: Sendable {
    let data: Data
    let omittedImageCount: Int
    let shrunkPages: [ExportPDFShrunkPage]
    let timing: PreviewRenderTiming?
}

enum ExportPDFMessage: ExportPDFFrame {
    static let maximumFrameBytes = 1024 * 1024
    static let maximumPDFBytes = 128 * 1024 * 1024
    static let maximumShrunkPages = 4096

    case asset(URL)
    case ready(bytes: Int, omissions: Int, shrunkPages: [ExportPDFShrunkPage], timing: PreviewRenderTiming?)
    case renderFailed(String)
    case captureFailed(ExportPDFCaptureError)
}

enum ExportPDFAsset: ExportPDFFrame {
    static let maximumFrameBytes = Int(MarkdownImageAssetPolicy.maximumFileSizeBytes) + 64 * 1024

    case image(URL, Data)
    case failure(PreviewAssetReadFailure)
}

struct ExportPDFTransport: Sendable {
    let input: FileHandle
    let output: FileHandle

    func send<Message: ExportPDFFrame>(_ message: Message) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(message)
        guard bytes.count <= Message.maximumFrameBytes else { throw CocoaError(.fileReadTooLarge) }
        var count = UInt64(bytes.count).bigEndian
        try withUnsafeBytes(of: &count) { try output.write(contentsOf: $0) }
        try output.write(contentsOf: bytes)
    }

    func receive<Message: ExportPDFFrame>(_ type: Message.Type) throws -> Message {
        let header = try read(MemoryLayout<UInt64>.size)
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard let count = Int(exactly: length), (1 ... Message.maximumFrameBytes).contains(count) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try PropertyListDecoder().decode(type, from: read(count))
    }

    func receiveArtifact(bytes: Int, omissions: Int, pages: [ExportPDFShrunkPage],
                         timing: PreviewRenderTiming?) throws -> ExportPDFArtifact
    {
        guard (1 ... ExportPDFMessage.maximumPDFBytes).contains(bytes), omissions >= 0,
              pages.count <= ExportPDFMessage.maximumShrunkPages,
              pages.allSatisfy({ $0.pageNumber > 0 && $0.scale.isFinite && $0.scale > 0 && $0.scale < 1 })
        else { throw CocoaError(.fileReadCorruptFile) }
        let data = try read(bytes)
        guard data.starts(with: "%PDF-".utf8), try input.read(upToCount: 1) == nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return ExportPDFArtifact(data: data, omittedImageCount: omissions, shrunkPages: pages, timing: timing)
    }

    private func read(_ count: Int) throws -> Data {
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
