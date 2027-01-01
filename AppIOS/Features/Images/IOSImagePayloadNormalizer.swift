import CoreGraphics
import Foundation
import ImageIO
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKitIOS

protocol IOSImageRasterTranscoding: Sendable {
    /// Decode a HEIC/HEIF payload and return newly encoded JPEG or PNG bytes.
    func pngData(fromHEIC data: Data) -> Data?
}

/// ImageIO writes a JPEG container. Renaming a HEIC file is not conversion.
struct IOSImageIORasterTranscoder: IOSImageRasterTranscoding {
    static let jpegQuality: CGFloat = 0.88

    func pngData(fromHEIC data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              IOSImageRasterValidation.hasSafeDimensions(source),
              let image = uprightImage(from: source)
        else { return nil }
        let encoded = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            dest, image, [kCGImageDestinationLossyCompressionQuality: Self.jpegQuality] as CFDictionary
        )
        return CGImageDestinationFinalize(dest) ? encoded as Data : nil
    }

    /// A camera HEIC stores the sensor's pixels plus an EXIF orientation, and the JPEG
    /// written here carries no orientation, so the rotation is applied to the pixels.
    private func uprightImage(from source: CGImageSource) -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        let width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard orientation != 1, max(width, height) > 0 else {
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCache: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Signatures select the policy; successful immediate decoding proves this is an image payload.
enum IOSImageRasterValidation {
    static let maximumPixelCount: Int64 = 64_000_000
    static let maximumSidePixels = 16384

    static func hasSafeDimensions(_ source: CGImageSource) -> Bool {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= maximumSidePixels, height <= maximumSidePixels
        else { return false }
        return Int64(width) * Int64(height) <= maximumPixelCount
    }

    static func isCompleteImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete,
              hasSafeDimensions(source)
        else { return false }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 16,
            kCGImageSourceShouldCache: false,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return false }
        return thumb.width > 0 && thumb.height > 0
    }
}

enum IOSImageNormalizationError: Error, Equatable, Sendable {
    case unsupportedType, mismatchedRepresentation, tooLarge
    var workspaceFailure: IOSWorkspaceFailure {
        self == .tooLarge ? .tooLarge : .unsupportedType
    }
}

struct IOSImageNormalizedPayload: Sendable, Equatable {
    let bytes: Data
    let contentType: String
    let preferredFilename: String
}

/// Checks raster identity, policy, complete ImageIO source, and first-raster decoding before persistence.
struct IOSImagePayloadNormalizer: Sendable {
    let transcoder: any IOSImageRasterTranscoding

    init(transcoder: any IOSImageRasterTranscoding = IOSImageIORasterTranscoder()) {
        self.transcoder = transcoder
    }

    func normalize(bytes: Data, contentType: String, preferredFilename: String) throws -> IOSImageNormalizedPayload {
        if bytes.isEmpty { throw IOSImageNormalizationError.unsupportedType }
        let declared = IOSImageDeclaredType.parse(contentType)
        switch IOSImageByteSignature.sniff(bytes) {
        case .svg, .executable, .unknown:
            throw IOSImageNormalizationError.unsupportedType
        case .heic:
            return try normalizeHEIC(bytes: bytes, declared: declared, preferredFilename: preferredFilename)
        case let .raster(kind):
            return try normalizeRaster(
                bytes: bytes,
                kind: kind,
                declared: declared,
                preferredFilename: preferredFilename
            )
        }
    }

    private func normalizeHEIC(
        bytes: Data, declared: IOSImageDeclaredType, preferredFilename: String
    ) throws -> IOSImageNormalizedPayload {
        guard declared == .heic else { throw IOSImageNormalizationError.mismatchedRepresentation }
        let leaf = IOSImageFilename.leaf(preferredFilename)
        guard IOSImageFilename.isHEICLeaf(leaf) else { throw IOSImageNormalizationError.mismatchedRepresentation }
        try rejectIfTooLarge(bytes.count)
        guard let transcoded = transcoder.pngData(fromHEIC: bytes),
              case let .raster(kind) = IOSImageByteSignature.sniff(transcoded),
              kind == .jpeg || kind == .png
        else { throw IOSImageNormalizationError.unsupportedType }
        try rejectIfTooLarge(transcoded.count)
        if !(transcoder is IOSImageIORasterTranscoder), !IOSImageRasterValidation.isCompleteImage(transcoded) {
            throw IOSImageNormalizationError.unsupportedType
        }
        return IOSImageNormalizedPayload(
            bytes: transcoded, contentType: kind.mimeType,
            preferredFilename: IOSImageFilename.replacingExtension(leaf, with: kind.canonicalExtension)
        )
    }

    private func normalizeRaster(
        bytes: Data, kind: IOSImageRasterKind, declared: IOSImageDeclaredType, preferredFilename: String
    ) throws -> IOSImageNormalizedPayload {
        guard declared.rasterKind == kind else { throw IOSImageNormalizationError.mismatchedRepresentation }
        let leaf = IOSImageFilename.leaf(preferredFilename)
        guard IOSImageFilename.extensionMatches(leaf, kind: kind) else {
            throw IOSImageNormalizationError.mismatchedRepresentation
        }
        try rejectIfTooLarge(bytes.count)
        guard IOSImageRasterValidation.isCompleteImage(bytes) else {
            throw IOSImageNormalizationError.unsupportedType
        }
        return IOSImageNormalizedPayload(
            bytes: bytes, contentType: kind.mimeType,
            preferredFilename: IOSImageFilename.ensuringExtension(leaf, kind: kind)
        )
    }

    private func rejectIfTooLarge(_ count: Int) throws {
        if Int64(count) > MarkdownImageAssetPolicy.maximumFileSizeBytes {
            throw IOSImageNormalizationError.tooLarge
        }
    }
}

enum IOSImageRasterKind: Equatable, Sendable {
    case png, jpeg, gif, webp

    var mimeType: String {
        switch self {
        case .png: "image/png"
        case .jpeg: "image/jpeg"
        case .gif: "image/gif"
        case .webp: "image/webp"
        }
    }

    var canonicalExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        case .gif: "gif"
        case .webp: "webp"
        }
    }
}

enum IOSImageDeclaredType: Equatable, Sendable {
    case raster(IOSImageRasterKind), heic, other

    var rasterKind: IOSImageRasterKind? {
        if case let .raster(kind) = self { return kind }
        return nil
    }

    static func parse(_ contentType: String) -> IOSImageDeclaredType {
        let token = contentType.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch token {
        case "image/png", "public.png": return .raster(.png)
        case "image/jpeg", "image/jpg", "public.jpeg": return .raster(.jpeg)
        case "image/gif", "public.gif": return .raster(.gif)
        case "image/webp", "public.webp", "org.webmproject.webp": return .raster(.webp)
        case "image/heic", "image/heif", "public.heic", "public.heif": return .heic
        default: return .other
        }
    }
}

enum IOSImageByteSignature: Equatable, Sendable {
    case raster(IOSImageRasterKind), heic, svg, executable, unknown

    static func sniff(_ data: Data) -> IOSImageByteSignature {
        if isExecutable(data) { return .executable }
        if isSVG(data) { return .svg }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .raster(.png) }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return .raster(.jpeg) }
        if data.starts(with: Data("GIF87a".utf8)) || data.starts(with: Data("GIF89a".utf8)) { return .raster(.gif) }
        if data.count >= 12, data.prefix(4) == Data("RIFF".utf8), data.subdata(in: 8 ..< 12) == Data("WEBP".utf8) {
            return .raster(.webp)
        }
        return hasHEIC(data) ? .heic : .unknown
    }

    private static func hasHEIC(_ data: Data) -> Bool {
        guard data.count >= 12, ascii(data, 4, 4) == "ftyp" else { return false }
        let boxLength = min(data.count, Int(data.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }))
        guard boxLength >= 12 else { return false }
        var brands = [ascii(data, 8, 4)]
        var offset = 16
        while offset + 4 <= boxLength {
            brands.append(ascii(data, offset, 4))
            offset += 4
        }
        brands.removeAll(where: \.isEmpty)
        let heic: Set = ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs", "mif1"]
        guard let major = brands.first, major != "avif", major != "avis" else { return false }
        return brands.contains(where: heic.contains)
    }

    private static func isSVG(_ data: Data) -> Bool {
        let asciiBytes = data.prefix(512).map { $0 < 0x80 ? $0 : 0x20 }
        let prefix = (String(bytes: asciiBytes, encoding: .ascii) ?? "").lowercased()
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("<svg") || (trimmed.hasPrefix("<?xml") && prefix.contains("<svg"))
    }

    private static func isExecutable(_ data: Data) -> Bool {
        let prefixes: [[UInt8]] = [
            [0x4D, 0x5A], [0x7F, 0x45, 0x4C, 0x46], [0xFE, 0xED, 0xFA, 0xCE],
            [0xFE, 0xED, 0xFA, 0xCF], [0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE], [0x23, 0x21],
        ]
        return prefixes.contains { data.starts(with: $0) }
    }

    private static func ascii(_ data: Data, _ offset: Int, _ count: Int) -> String {
        guard offset >= 0, count > 0, offset + count <= data.count else { return "" }
        return String(bytes: data[offset ..< (offset + count)], encoding: .ascii) ?? ""
    }
}

enum IOSImageFilename {
    private static let extensionKinds: [String: IOSImageRasterKind] = [
        "png": .png, "jpg": .jpeg, "jpeg": .jpeg, "gif": .gif, "webp": .webp,
    ]

    static func leaf(_ preferred: String) -> String {
        let leaf = preferred.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        return (leaf.isEmpty || leaf == "." || leaf == "..") ? "image" : leaf
    }

    static func rasterKind(of leaf: String) -> IOSImageRasterKind? {
        extensionKinds[(leaf as NSString).pathExtension.lowercased()]
    }

    static func extensionMatches(_ leaf: String, kind: IOSImageRasterKind) -> Bool {
        let ext = (leaf as NSString).pathExtension.lowercased()
        return ext.isEmpty || rasterKind(of: leaf) == kind
    }

    static func isHEICLeaf(_ leaf: String) -> Bool {
        let ext = (leaf as NSString).pathExtension.lowercased()
        return ext.isEmpty || ext == "heic" || ext == "heif"
    }

    static func ensuringExtension(_ leaf: String, kind: IOSImageRasterKind) -> String {
        rasterKind(of: leaf) == kind ? leaf : replacingExtension(leaf, with: kind.canonicalExtension)
    }

    static func replacingExtension(_ leaf: String, with pathExtension: String) -> String {
        let stem = (leaf as NSString).deletingPathExtension
        return "\((stem.isEmpty || stem == ".") ? "image" : stem).\(pathExtension)"
    }
}
