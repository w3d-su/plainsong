import Foundation
import MarkdownCore
import PreviewKit

/// The editor receives only small control messages. The other direction carries
/// the source (binary plists may encode it as UTF-16) or one 10 MiB raster plus metadata.
protocol ExportPDFFrame: Codable, Sendable {
    static var maximumFrameBytes: Int { get }
}

/// The renderer already produces the completed standalone HTML before PDF capture.
/// Only the host selects which bytes to return and which limits to enforce.
enum ExportRendererOutput: String, Codable, Sendable {
    case html
    case pdf

    var maximumBytes: Int {
        switch self {
        case .html: 64 * 1024 * 1024
        case .pdf: 128 * 1024 * 1024
        }
    }

    func sizeFailure(forByteCount count: Int) -> ExportPDFMessage? {
        guard count > maximumBytes else { return nil }
        switch self {
        case .html: return .renderFailed("html-too-large")
        case .pdf: return .renderFailed("pdf-too-large")
        }
    }

    func accepts(_ data: Data) -> Bool {
        switch self {
        case .html:
            return data.starts(with: "<!DOCTYPE html>\n".utf8)
                && data.suffix(8).elementsEqual("</html>\n".utf8)
                && Self.isValidUTF8(data)
        case .pdf:
            let trailer = data.suffix(32)
            guard let end = trailer.lastIndex(where: { ![9, 10, 13, 32].contains($0) }) else { return false }
            return data.starts(with: "%PDF-".utf8) && trailer[...end].suffix(5).elementsEqual("%%EOF".utf8)
        }
    }

    /// Validate in place. A complete HTML document may already occupy 64 MiB.
    private static func isValidUTF8(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            #if compiler(>=6.2)
                if #available(macOS 26, *) {
                    do {
                        _ = try UTF8Span(validating: bytes.bindMemory(to: UInt8.self).span)
                        return true
                    } catch {
                        return false
                    }
                }
            #endif
            return validateUTF8Scalars(bytes)
        }
    }

    /// Streaming fallback for deployment targets that predate UTF8Span.
    static func validateUTF8Scalars(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var iterator = bytes.makeIterator()
        var decoder = Unicode.UTF8()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue: continue
            case .emptyInput: return true
            case .error: return false
            }
        }
    }
}

struct ExportPDFRequest: ExportPDFFrame {
    static let maximumFrameBytes = 129 * 1024 * 1024

    let output: ExportRendererOutput
    let text: String
    let version: Int
    let fileKind: FileKind
    let fileURL: URL?
    let assets: PreviewAssetContext
    let theme: String
    let lineBreaks: PreviewLineBreaks
}

struct ExportRenderArtifact: Sendable {
    let data: Data
    let omittedImageCount: Int
    let shrunkPages: [ExportPDFShrunkPage]
    let timing: PreviewRenderTiming?
}

enum ExportPDFMessage: ExportPDFFrame {
    static let maximumFrameBytes = 1024 * 1024
    static let maximumShrunkPages = 4096

    case asset(URL)
    /// Only the revision confirmed by renderComplete identifies this artifact.
    case ready(
        version: Int,
        bytes: Int,
        omissions: Int,
        shrunkPages: [ExportPDFShrunkPage],
        timing: PreviewRenderTiming?
    )
    case renderFailed(String)
    case captureFailed(ExportPDFCaptureError)
}

enum ExportPDFAsset: ExportPDFFrame {
    static let maximumFrameBytes = Int(MarkdownImageAssetPolicy.maximumFileSizeBytes) + 64 * 1024

    case image(URL, Data)
    case failure(PreviewAssetReadFailure)
}

/// Only a broken stream needs an exit check before reporting failure. Invalid
/// frames and policy refusals must stop a still-running peer immediately.
enum ExportPDFStreamError: Error {
    case unexpectedEOF
    case writeFailed(Error)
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
        do {
            try withUnsafeBytes(of: &count) { try output.write(contentsOf: $0) }
            try output.write(contentsOf: bytes)
        } catch {
            throw ExportPDFStreamError.writeFailed(error)
        }
    }

    func receive<Message: ExportPDFFrame>(_ type: Message.Type) throws -> Message {
        let header = try read(MemoryLayout<UInt64>.size)
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        guard let count = Int(exactly: length), (1 ... Message.maximumFrameBytes).contains(count) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try PropertyListDecoder().decode(type, from: read(count))
    }

    /// A size refusal is the entire reply. Only a ready frame carries a payload.
    func sendArtifact(_ artifact: ExportRenderArtifact, for format: ExportRendererOutput, version: Int) throws {
        let count = artifact.data.count
        if let failure = format.sizeFailure(forByteCount: count) {
            return try send(failure)
        }
        try send(ExportPDFMessage.ready(
            version: version, bytes: count, omissions: artifact.omittedImageCount,
            shrunkPages: artifact.shrunkPages, timing: artifact.timing
        ))
        try output.write(contentsOf: artifact.data)
    }

    func receiveArtifact(for format: ExportRendererOutput, bytes: Int, omissions: Int, pages: [ExportPDFShrunkPage],
                         timing: PreviewRenderTiming?) throws -> ExportRenderArtifact
    {
        guard (1 ... format.maximumBytes).contains(bytes), omissions >= 0,
              format == .pdf || pages.isEmpty,
              pages.count <= ExportPDFMessage.maximumShrunkPages,
              pages.allSatisfy({ $0.pageNumber > 0 && $0.scale.isFinite && $0.scale > 0 && $0.scale < 1 })
        else { throw CocoaError(.fileReadCorruptFile) }
        let data = try read(bytes)
        guard format.accepts(data), try (input.read(upToCount: 1) ?? Data()).isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return ExportRenderArtifact(data: data, omittedImageCount: omissions, shrunkPages: pages, timing: timing)
    }

    /// The host validates the artifact and then closes its request pipe. The renderer
    /// uses EOF as the release point for normal process exit.
    func requireEOF() throws {
        guard try (input.read(upToCount: 1) ?? Data()).isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    private func read(_ count: Int) throws -> Data {
        var buffer = Data()
        // Callers validate the declared size against the limit for this frame first.
        buffer.reserveCapacity(count)
        while buffer.count < count {
            guard let chunk = try input.read(upToCount: min(64 * 1024, count - buffer.count)), !chunk.isEmpty else {
                throw ExportPDFStreamError.unexpectedEOF
            }
            buffer.append(chunk)
        }
        return buffer
    }
}
