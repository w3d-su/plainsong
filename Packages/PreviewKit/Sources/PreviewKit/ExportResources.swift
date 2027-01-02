import Foundation
import ImageIO
import MarkdownCore
import os
import UniformTypeIdentifiers

public enum ExportFileName {
    /// The title for the suggested file name: only a non-empty YAML string.
    static func frontmatterTitle(in source: String) -> String? {
        Frontmatter.exportTitle(from: source)
    }

    public static func make(for fileURL: URL?, source: String = "", pathExtension: String = "html") -> String {
        let raw = frontmatterTitle(in: source).map(sanitize).flatMap { $0.isEmpty ? nil : $0 }
            ?? sanitize(fileURL?.deletingPathExtension().lastPathComponent ?? "")
        return "\(raw.isEmpty ? "Untitled" : raw).\(pathExtension)"
    }

    private static func sanitize(_ value: String) -> String {
        let cleaned = String(String.UnicodeScalarView(value.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || $0 == "/" || $0 == ":" ? "-" : $0
        }))
        var bounded = ""
        for ch in cleaned.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "." }) {
            guard ch.utf8.count <= 200 - bounded.utf8.count else { break }
            bounded.append(ch)
        }
        return bounded
    }
}

enum ExportFontManifest {
    private struct Document: Decodable { let format: String, files: [String] }
    private static let uriCache = OSAllocatedUnfairLock(initialState: [String: String]())

    static func woff2FileNames(in previewDir: URL?) -> Set<String> {
        guard let dir = previewDir, let data = try? Data(contentsOf: dir.appendingPathComponent("font-manifest.json")),
              let doc = try? JSONDecoder().decode(Document.self, from: data), doc.format == "woff2" else { return [] }
        return Set(doc.files.filter { name in
            name.hasSuffix(".woff2") && name.count > 6 && name.count < 200
                && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        })
    }

    static func dataURI(for source: String, fontDirectory: URL, manifest: Set<String>) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(".."), !trimmed.contains("\\") else { return nil }
        let name = ((trimmed.split(separator: "?", maxSplits: 1).first.map(String.init) ?? trimmed) as NSString)
            .lastPathComponent
        guard manifest.contains(name) else { return nil }
        let dir = fontDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let url = dir.appendingPathComponent(name, isDirectory: false).standardizedFileURL.resolvingSymlinksInPath()
        let path = url.path(percentEncoded: false)
        guard url.lastPathComponent == name,
              AssetContainment.isContained(path: path, within: AssetContainment.directoryPath(dir)) else { return nil }
        if let hit = uriCache.withLock({ $0[path] }) { return hit }
        guard let data = try? Data(contentsOf: url), !data.isEmpty, data.count <= 1_048_576 else { return nil }
        let uri = "data:font/woff2;base64,\(data.base64EncodedString())"
        uriCache.withLock { if $0.count < 64 { $0[path] = uri } }
        return uri
    }
}

enum ExportRasterSniffer {
    static let maximumRasterBytes = MarkdownImageAssetPolicy.maximumFileSizeBytes, maximumPixelCount = 268_435_456
    private static let allowedMIMEs: [String: String] = [
        UTType.png.identifier: "image/png", UTType.jpeg.identifier: "image/jpeg",
        UTType.gif.identifier: "image/gif", UTType.webP.identifier: "image/webp",
    ]

    /// Returns an allowlisted raster MIME type only after ImageIO actually decodes the
    /// first frame. `CGImageSourceGetType` alone reads the signature, so a header-only or
    /// corrupt-body PNG would pass it. A small thumbnail forces the full decode while
    /// bounding the decoded bitmap, which a full-size image would not.
    static func decodedMIMEType(of data: Data) -> String? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, opts),
              let uti = CGImageSourceGetType(src) as String?, let mime = allowedMIMEs[uti],
              CGImageSourceGetStatus(src) == .statusComplete, CGImageSourceGetCount(src) > 0,
              CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, opts) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, width > 0, height > 0
        else { return nil }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        let thumbOpts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 16,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: false,
        ] as CFDictionary
        guard !overflow, pixels <= maximumPixelCount else { return nil }
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts),
              thumb.width > 0, thumb.height > 0 else { return nil }
        return mime
    }
}

enum ExportRasterDataURI {
    struct Normalized: Equatable { let mimeType: String, data: Data, uri: String }

    static func normalized(from source: String) -> Normalized? {
        let maxB = ExportRasterSniffer.maximumRasterBytes
        guard let (params, payload) = split(source), params.count == 2, params[1] == "base64",
              MarkdownImageAssetPolicy.mimeTypesByPathExtension.values.contains(params[0]),
              payload.count <= ((Int(maxB) + 2) / 3) * 4 + 4,
              let data = Data(base64Encoded: String(payload)), data.count <= maxB,
              ExportRasterSniffer.decodedMIMEType(of: data) == params[0] else { return nil }
        return .init(mimeType: params[0], data: data, uri: "data:\(params[0]);base64,\(data.base64EncodedString())")
    }

    static func split(_ source: String) -> (params: [String], payload: Substring)? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comma = trimmed.firstIndex(of: ","),
              trimmed[..<comma].lowercased().hasPrefix("data:") else { return nil }
        let params = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5) ..< comma]
            .split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return (params, trimmed[trimmed.index(after: comma)...])
    }
}

enum ExportResourceResolver {
    private typealias Desc = ExportResourceDescriptor
    private typealias Outcome = ExportResourceOutcome
    private typealias Norm = ExportRasterDataURI.Normalized
    static let maximumDistinctDecodedRasterBytes: Int64 = 32 * 1024 * 1024
    static let exportImageSizeLimitReason = "Export image size limit"
    private enum Decision { case accepted(String), omitted(String) }
    private enum Step { case resolved(Outcome), load(URL, String) }

    static func resolve(
        _ resources: [ExportResourceDescriptor], assetRoot: URL?, previewDirectory: URL?,
        normalizeDataURI: (String) -> ExportRasterDataURI.Normalized? = ExportRasterDataURI.normalized(from:)
    ) -> [ExportResourceOutcome] {
        var state = State(assetRoot: assetRoot, previewDir: previewDirectory)
        return resources.map { res in
            autoreleasepool { // BUG-17: drain transient CGImage/Data allocations per image.
                switch state.prepare(res, normalize: normalizeDataURI) {
                case let .resolved(out): out
                case let .load(url, id):
                    state.finish(res, id: id, Result { try AssetURLPolicy.loadAsset(at: url, inside: assetRoot) })
                }
            }
        }
    }

    static func resolve(
        _ resources: [ExportResourceDescriptor], assetRoot: URL?, previewDirectory: URL?,
        loadAsset: @escaping @Sendable (URL) async throws -> AssetURLPolicyResult
    ) async -> [ExportResourceOutcome] {
        var state = State(assetRoot: assetRoot, previewDir: previewDirectory)
        var outcomes: [Outcome] = []
        outcomes.reserveCapacity(resources.count)
        for res in resources {
            switch state.prepare(res, normalize: ExportRasterDataURI.normalized(from:)) {
            case let .resolved(out): outcomes.append(out)
            case let .load(url, id):
                let loaded: Result<AssetURLPolicyResult, Error>
                do { loaded = try await .success(loadAsset(url)) } catch { loaded = .failure(error) }
                guard !Task.isCancelled else {
                    outcomes.append(.omit(res, reason: "cancelled"))
                    continue
                }
                outcomes.append(autoreleasepool { state.finish(res, id: id, loaded) })
            }
        }
        return outcomes
    }

    private struct State {
        let manifest: Set<String>, fontDir: URL?, resolver: AssetURLResolver?
        var decisions: [String: Decision] = [:], totalBytes: Int64 = 0

        init(assetRoot: URL?, previewDir: URL?) {
            manifest = ExportFontManifest.woff2FileNames(in: previewDir)
            fontDir = previewDir?.appendingPathComponent("fonts", isDirectory: true)
            resolver = assetRoot.map(AssetURLResolver.init(allowedRoot:))
        }

        mutating func prepare(_ res: Desc, normalize: (String) -> Norm?) -> Step {
            guard !Task.isCancelled else { return .resolved(.omit(res, reason: "cancelled")) }
            if res.kind == .font {
                guard let dir = fontDir, let uri = ExportFontManifest.dataURI(
                    for: res.src,
                    fontDirectory: dir,
                    manifest: manifest
                )
                else { return .resolved(.omit(res, reason: "font-unavailable")) }
                return .resolved(.init(resourceID: res.resourceID, kind: .font, action: .embed, dataURI: uri))
            }
            let src = res.src.trimmingCharacters(in: .whitespacesAndNewlines), lower = src.lowercased()
            guard !src.isEmpty else { return .resolved(.omit(res, reason: "missing")) }
            if lower.hasPrefix("data:") { return .resolved(resolveDataImage(res, source: src, normalize: normalize)) }
            guard lower.hasPrefix("asset:") else { return .resolved(.omit(res, reason: "rejected-scheme")) }
            guard let resolver, let url = URL(string: src) else { return .resolved(.omit(res, reason: "unresolved")) }
            let fileURL: URL
            do { fileURL = try resolver.resolve(url) } catch {
                let reason = (error as? AssetURLResolverError) == .pathEscapesRoot ? "escapes-root" : "unresolved"
                return .resolved(.omit(res, reason: reason))
            }
            let id = fileURL.path(percentEncoded: false)
            return repeated(res, id: id).map(Step.resolved) ?? .load(fileURL, id)
        }

        mutating func finish(_ res: Desc, id: String, _ loaded: Result<AssetURLPolicyResult, Error>) -> Outcome {
            switch loaded {
            case let .failure(err):
                let reason = switch err {
                case is CancellationError: "cancelled"
                case AssetURLResolverError.pathEscapesRoot, PreviewAssetReadFailure.outsideRoot: "escapes-root"
                case AssetURLPolicyError.fileTooLarge, PreviewAssetReadFailure.tooLarge: "too-large"
                default: "unresolved"
                }
                return omit(res, id: id, reason)
            case let .success(asset):
                guard ExportRasterSniffer.decodedMIMEType(of: asset.data) == asset.mimeType else {
                    return omit(res, id: id, "unsupported")
                }
                let uri = "data:\(asset.mimeType);base64,\(asset.data.base64EncodedString())"
                return accept(res, id: id, bytes: Int64(asset.data.count), uri: uri)
            }
        }

        private mutating func resolveDataImage(_ res: Desc, source: String, normalize: (String) -> Norm?) -> Outcome {
            let key = ExportRasterDataURI.split(source).map { "data:\($0.params.joined(separator: ";")),\($0.payload)" }
                ?? source.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hit = repeated(res, id: key) { return hit }
            guard let norm = normalize(source) else { return omit(res, id: key, "malformed-data") }
            let len = Int64(norm.data.count)
            let out = repeated(res, id: norm.uri) ?? accept(res, id: norm.uri, bytes: len, uri: norm.uri)
            decisions[key] = decisions[norm.uri]
            return out
        }

        private func repeated(_ res: Desc, id: String) -> Outcome? {
            switch decisions[id] {
            case let .accepted(first): Outcome(
                    resourceID: res.resourceID,
                    kind: .image,
                    action: .embed,
                    dataURIFrom: first
                )
            case let .omitted(reason): .omit(res, reason: reason)
            case nil: nil
            }
        }

        private mutating func omit(_ res: Desc, id: String, _ reason: String) -> Outcome {
            decisions[id] = .omitted(reason)
            return .omit(res, reason: reason)
        }

        private mutating func accept(_ res: Desc, id: String, bytes: Int64, uri: @autoclosure () -> String) -> Outcome {
            let next = totalBytes.addingReportingOverflow(bytes)
            guard !next.overflow, next.partialValue <= maximumDistinctDecodedRasterBytes else {
                return omit(res, id: id, exportImageSizeLimitReason)
            }
            totalBytes = next.partialValue
            decisions[id] = .accepted(res.resourceID)
            return Outcome(resourceID: res.resourceID, kind: .image, action: .embed, dataURI: uri())
        }
    }
}
