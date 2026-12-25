import Foundation
import ImageIO
import MarkdownCore
import os
import UniformTypeIdentifiers

public enum ExportFileName {
    /// BUG-22: single canonical frontmatter title reader shared by HTML export and filename builder.
    static func frontmatterTitle(in source: String) -> String? {
        let parsed = Frontmatter.parse(source)
        guard !parsed.isMalformed,
              let title = parsed.block?.fieldValues["title"]?.stringValue
        else { return nil }
        return title
    }

    public static func make(for fileURL: URL?, source: String = "", pathExtension: String = "html") -> String {
        if let title = frontmatterTitle(in: source) {
            let clean = sanitize(title)
            if !clean.isEmpty { return "\(clean).\(pathExtension)" }
        }
        let fallback = sanitize(fileURL?.deletingPathExtension().lastPathComponent ?? "")
        return "\(fallback.isEmpty ? "Untitled" : fallback).\(pathExtension)"
    }

    private static func sanitize(_ value: String) -> String {
        var cleaned = ""
        for scalar in value.unicodeScalars {
            let replace = CharacterSet.controlCharacters.contains(scalar) || scalar == "/" || scalar == ":"
            cleaned.unicodeScalars.append(replace ? "-" : scalar)
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "." })
        var bounded = ""
        for ch in trimmed {
            guard ch.utf8.count <= 200 - bounded.utf8.count else { break }
            bounded.append(ch)
        }
        return bounded
    }
}

// MARK: - Bundled WOFF2 Font Manifest & Process-Wide Data URI Cache

enum ExportFontManifest {
    private struct Document: Decodable { let format: String; let files: [String] }
    private static let maximumFontBytes = 1_048_576
    private static let uriCache = OSAllocatedUnfairLock(initialState: [String: String]())

    static func woff2FileNames(in previewDirectory: URL?) -> Set<String> {
        guard let dir = previewDirectory,
              let data = try? Data(contentsOf: dir.appendingPathComponent("font-manifest.json")),
              let manifest = try? JSONDecoder().decode(Document.self, from: data),
              manifest.format == "woff2"
        else { return [] }
        return Set(manifest.files.filter(isBundledWoff2Name))
    }

    static func dataURI(fileName: String, fontDirectory: URL, manifest: Set<String>) -> String? {
        guard manifest.contains(fileName), isBundledWoff2Name(fileName) else { return nil }
        let dir = fontDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let fileURL = dir.appendingPathComponent(fileName, isDirectory: false)
            .standardizedFileURL.resolvingSymlinksInPath()
        let dirPath = AssetContainment.directoryPath(dir)
        let filePath = fileURL.path(percentEncoded: false)
        guard fileURL.lastPathComponent == fileName,
              AssetContainment.isContained(path: filePath, within: dirPath) else { return nil }
        // Cache immutable bundled woff2 URIs across exports in the process.
        if let cached = uriCache.withLock({ $0[filePath] }) { return cached }
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty, data.count <= maximumFontBytes else {
            return nil
        }
        let uri = "data:font/woff2;base64,\(data.base64EncodedString())"
        uriCache.withLock { if $0.count < 64 { $0[filePath] = uri } }
        return uri
    }

    static func bundledFileName(from source: String) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(".."), !trimmed.contains("\\") else { return nil }
        let path = trimmed.split(separator: "?", maxSplits: 1).first.map(String.init) ?? trimmed
        let name = (path as NSString).lastPathComponent
        guard isBundledWoff2Name(name) || isDroppedFontName(name) else { return nil }
        return name
    }

    private static func isBundledWoff2Name(_ name: String) -> Bool {
        name.hasSuffix(".woff2") && name.count > 6 && name.count < 200
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    private static func isDroppedFontName(_ name: String) -> Bool {
        name.hasSuffix(".woff") || name.hasSuffix(".ttf") || name.hasSuffix(".otf")
    }
}

// MARK: - Raster Sniffer & Data URI Normalization

enum ExportRasterSniffer {
    static let maximumRasterBytes = MarkdownImageAssetPolicy.maximumFileSizeBytes
    static let maximumPixelCount = 268_435_456
    private static let decodeProofMaxPixels = 16

    static func decodedMIMEType(of data: Data) -> String? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, opts),
              let uti = CGImageSourceGetType(source) as String?,
              let mime = allowlistedMIME(uti),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              hasAcceptablePixelCount(source)
        else { return nil }
        let thumbOpts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeProofMaxPixels,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false,
        ] as CFDictionary
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts),
              decoded.width > 0, decoded.height > 0 else { return nil }
        return mime
    }

    private static func hasAcceptablePixelCount(_ source: CGImageSource) -> Bool {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, opts) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return false }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && pixels <= maximumPixelCount
    }

    private static func allowlistedMIME(_ id: String) -> String? {
        switch id {
        case UTType.png.identifier: "image/png"
        case UTType.jpeg.identifier: "image/jpeg"
        case UTType.gif.identifier: "image/gif"
        case UTType.webP.identifier: "image/webp"
        default: nil
        }
    }
}

enum ExportRasterDataURI {
    struct Normalized: Equatable { let mimeType: String; let data: Data; let uri: String }

    static func normalized(from source: String) -> Normalized? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comma = trimmed.firstIndex(of: ","), trimmed[..<comma].lowercased().hasPrefix("data:") else {
            return nil
        }
        let meta = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5) ..< comma]
        let payload = trimmed[trimmed.index(after: comma)...]
        let maxBase64 = ((Int(ExportRasterSniffer.maximumRasterBytes) + 2) / 3) * 4 + 4
        guard let mime = declaredImageMIME(meta), payload.count <= maxBase64,
              let data = Data(base64Encoded: String(payload)),
              data.count <= ExportRasterSniffer.maximumRasterBytes,
              ExportRasterSniffer.decodedMIMEType(of: data) == mime
        else { return nil }
        return Normalized(mimeType: mime, data: data, uri: "data:\(mime);base64,\(data.base64EncodedString())")
    }

    static func lookupKey(from source: String) -> String {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comma = trimmed.firstIndex(of: ","), trimmed[..<comma].lowercased().hasPrefix("data:") else {
            return trimmed
        }
        let meta = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5) ..< comma]
        let params = meta.split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return "data:\(params.joined(separator: ";"))\(trimmed[comma...])"
    }

    private static func declaredImageMIME(_ meta: Substring) -> String? {
        let parts = meta.split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard parts.count == 2, parts[1] == "base64",
              MarkdownImageAssetPolicy.mimeTypesByPathExtension.values.contains(parts[0])
        else { return nil }
        return parts[0]
    }
}

// MARK: - Export Resource Resolver

enum ExportResourceResolver {
    static let maximumDistinctDecodedRasterBytes: Int64 = 32 * 1024 * 1024
    static let exportImageSizeLimitReason = "Export image size limit"

    private struct FontSource {
        let manifest: Set<String>
        let directory: URL?
        init(previewDirectory: URL?) {
            manifest = ExportFontManifest.woff2FileNames(in: previewDirectory)
            directory = previewDirectory?.appendingPathComponent("fonts", isDirectory: true)
        }
    }

    private struct RasterBudget {
        var decisions: [String: ImageDecision] = [:]
        var totalBytes: Int64 = 0
    }

    private enum ImageDecision {
        case accepted(firstResourceID: String)
        case omitted(reason: String)
    }

    private enum Step {
        case resolved(ExportResourceOutcome)
        case loadAsset(fileURL: URL, identity: String)
    }

    static func resolve(
        _ resources: [ExportResourceDescriptor],
        assetRoot: URL?,
        previewDirectory: URL?,
        normalizeDataURI: (String) -> ExportRasterDataURI.Normalized? = ExportRasterDataURI.normalized(from:)
    ) -> [ExportResourceOutcome] {
        let fonts = FontSource(previewDirectory: previewDirectory)
        let resolver = assetRoot.map(AssetURLResolver.init(allowedRoot:))
        var state = RasterBudget()
        return resources.map { resource in
            // BUG-17 fix: drain transient CGImage/Data allocations per image on macOS too.
            autoreleasepool {
                switch prepare(resource, fonts: fonts, resolver: resolver, normalize: normalizeDataURI, state: &state) {
                case let .resolved(outcome): return outcome
                case let .loadAsset(fileURL, identity):
                    let loaded = Result { try AssetURLPolicy.loadAsset(at: fileURL, inside: assetRoot) }
                    return finishAsset(resource, identity: identity, loaded: loaded, state: &state)
                }
            }
        }
    }

    static func resolve(
        _ resources: [ExportResourceDescriptor],
        assetRoot: URL?,
        previewDirectory: URL?,
        loadAsset: @escaping @Sendable (URL) async throws -> AssetURLPolicyResult
    ) async -> [ExportResourceOutcome] {
        let fonts = FontSource(previewDirectory: previewDirectory)
        let resolver = assetRoot.map(AssetURLResolver.init(allowedRoot:))
        var state = RasterBudget()
        var outcomes: [ExportResourceOutcome] = []
        outcomes.reserveCapacity(resources.count)
        for resource in resources {
            switch prepare(
                resource, fonts: fonts, resolver: resolver,
                normalize: ExportRasterDataURI.normalized(from:), state: &state
            ) {
            case let .resolved(outcome):
                outcomes.append(outcome)
            case let .loadAsset(fileURL, identity):
                let loaded: Result<AssetURLPolicyResult, Error>
                do { loaded = try await .success(loadAsset(fileURL)) } catch { loaded = .failure(error) }
                guard !Task.isCancelled else {
                    outcomes.append(.omit(resource, reason: "cancelled"))
                    continue
                }
                outcomes.append(autoreleasepool {
                    finishAsset(resource, identity: identity, loaded: loaded, state: &state)
                })
            }
        }
        return outcomes
    }

    private static func prepare(
        _ res: ExportResourceDescriptor, fonts: FontSource, resolver: AssetURLResolver?,
        normalize: (String) -> ExportRasterDataURI.Normalized?, state: inout RasterBudget
    ) -> Step {
        guard !Task.isCancelled else { return .resolved(.omit(res, reason: "cancelled")) }
        if res.kind == .font {
            guard let dir = fonts.directory, let name = ExportFontManifest.bundledFileName(from: res.src),
                  let uri = ExportFontManifest.dataURI(fileName: name, fontDirectory: dir, manifest: fonts.manifest)
            else { return .resolved(.omit(res, reason: "font-unavailable")) }
            return .resolved(ExportResourceOutcome(
                resourceID: res.resourceID, kind: .font, action: .embed, dataURI: uri
            ))
        }
        let src = res.src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else { return .resolved(.omit(res, reason: "missing")) }
        if src.lowercased().hasPrefix("data:") {
            return .resolved(resolveDataImage(res, source: src, normalize: normalize, state: &state))
        }
        guard src.lowercased().hasPrefix("asset:") else { return .resolved(.omit(res, reason: "rejected-scheme")) }
        guard let resolver, let url = URL(string: src) else { return .resolved(.omit(res, reason: "unresolved")) }
        let fileURL: URL
        do {
            fileURL = try resolver.resolve(url)
        } catch AssetURLResolverError.pathEscapesRoot {
            return .resolved(.omit(res, reason: "escapes-root"))
        } catch {
            return .resolved(.omit(res, reason: "unresolved"))
        }
        let id = fileURL.path(percentEncoded: false)
        if let repeated = repeatedOutcome(res, identity: id, state: state) { return .resolved(repeated) }
        return .loadAsset(fileURL: fileURL, identity: id)
    }

    private static func resolveDataImage(
        _ res: ExportResourceDescriptor, source: String,
        normalize: (String) -> ExportRasterDataURI.Normalized?, state: inout RasterBudget
    ) -> ExportResourceOutcome {
        let key = ExportRasterDataURI.lookupKey(from: source)
        if let repeated = repeatedOutcome(res, identity: key, state: state) { return repeated }
        guard let norm = normalize(source) else {
            state.decisions[key] = .omitted(reason: "malformed-data")
            return .omit(res, reason: "malformed-data")
        }
        let outcome = repeatedOutcome(res, identity: norm.uri, state: state)
            ?? accept(res, identity: norm.uri, byteCount: Int64(norm.data.count), dataURI: norm.uri, state: &state)
        state.decisions[key] = state.decisions[norm.uri]
        return outcome
    }

    private static func finishAsset(
        _ res: ExportResourceDescriptor, identity: String,
        loaded: Result<AssetURLPolicyResult, Error>, state: inout RasterBudget
    ) -> ExportResourceOutcome {
        let asset: AssetURLPolicyResult
        switch loaded {
        case let .success(val): asset = val
        case let .failure(err):
            let reason = omissionReason(for: err)
            state.decisions[identity] = .omitted(reason: reason)
            return .omit(res, reason: reason)
        }
        guard ExportRasterSniffer.decodedMIMEType(of: asset.data) == asset.mimeType else {
            state.decisions[identity] = .omitted(reason: "unsupported")
            return .omit(res, reason: "unsupported")
        }
        return accept(
            res, identity: identity, byteCount: Int64(asset.data.count),
            dataURI: "data:\(asset.mimeType);base64,\(asset.data.base64EncodedString())", state: &state
        )
    }

    private static func omissionReason(for error: Error) -> String {
        switch error {
        case is CancellationError: "cancelled"
        case AssetURLResolverError.pathEscapesRoot, PreviewAssetReadFailure.outsideRoot: "escapes-root"
        case AssetURLPolicyError.fileTooLarge, PreviewAssetReadFailure.tooLarge: "too-large"
        default: "unresolved"
        }
    }

    private static func repeatedOutcome(
        _ res: ExportResourceDescriptor, identity: String, state: RasterBudget
    ) -> ExportResourceOutcome? {
        switch state.decisions[identity] {
        case let .accepted(firstID):
            ExportResourceOutcome(resourceID: res.resourceID, kind: .image, action: .embed, dataURIFrom: firstID)
        case let .omitted(reason): .omit(res, reason: reason)
        case nil: nil
        }
    }

    private static func accept(
        _ res: ExportResourceDescriptor, identity: String, byteCount: Int64,
        dataURI: @autoclosure () -> String, state: inout RasterBudget
    ) -> ExportResourceOutcome {
        let next = state.totalBytes.addingReportingOverflow(byteCount)
        guard !next.overflow, next.partialValue <= maximumDistinctDecodedRasterBytes else {
            state.decisions[identity] = .omitted(reason: exportImageSizeLimitReason)
            return .omit(res, reason: exportImageSizeLimitReason)
        }
        state.totalBytes = next.partialValue
        state.decisions[identity] = .accepted(firstResourceID: res.resourceID)
        return ExportResourceOutcome(resourceID: res.resourceID, kind: .image, action: .embed, dataURI: dataURI())
    }
}
