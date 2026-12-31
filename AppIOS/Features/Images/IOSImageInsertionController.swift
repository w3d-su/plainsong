import CoreGraphics
import EditorKitIOS
import Foundation
import ImageIO
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceCore
import WorkspaceKitIOS

protocol IOSImageRasterTranscoding: Sendable { func pngData(fromHEIC data: Data) -> Data? }

struct IOSImageIORasterTranscoder: IOSImageRasterTranscoding {
    static let jpegQuality: CGFloat = 0.88

    func pngData(fromHEIC data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              IOSImageRasterValidation.hasSafeDimensions(src) else { return nil }
        let ps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let ori = (ps?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        let side = max((ps?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0,
                       (ps?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0)
        let thOpts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceShouldCache: false]
        let img = ori != 1 && side > 0 ? CGImageSourceCreateThumbnailAtIndex(src, 0, thOpts as CFDictionary)
            : CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        let out = NSMutableData()
        guard let img, let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
            dst,
            img,
            [kCGImageDestinationLossyCompressionQuality: Self.jpegQuality] as CFDictionary
        )
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }
}

enum IOSImageRasterValidation {
    static let maximumPixelCount: Int64 = 64_000_000, maximumSidePixels = 16384

    static func hasSafeDimensions(_ src: CGImageSource) -> Bool {
        guard let ps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let wd = (ps[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let ht = (ps[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              wd > 0, ht > 0, wd <= maximumSidePixels, ht <= maximumSidePixels else { return false }
        return Int64(wd) * Int64(ht) <= maximumPixelCount
    }

    static func isCompleteImage(_ data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0,
              CGImageSourceGetStatus(src) == .statusComplete, hasSafeDimensions(src) else { return false }
        let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 16,
                    kCGImageSourceShouldCache: false] as [CFString: Any] as CFDictionary
        guard let th = CGImageSourceCreateThumbnailAtIndex(src, 0, opts),
              CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete else { return false }
        return th.width > 0 && th.height > 0
    }
}

enum IOSImageNormalizationError: Error, Equatable, Sendable { case unsupportedType, mismatchedRepresentation, tooLarge }
struct IOSImageNormalizedPayload: Sendable, Equatable {
    let bytes: Data, contentType: String, preferredFilename: String
}

enum IOSImageRasterKind: String, Equatable, Sendable { case png, jpeg, gif, webp }

enum IOSImageDeclaredType: Equatable, Sendable {
    case raster(IOSImageRasterKind), heic, other
    private static let map: [String: Self] = [
        "image/png": .raster(.png), "public.png": .raster(.png), "image/jpeg": .raster(.jpeg),
        "image/jpg": .raster(.jpeg), "public.jpeg": .raster(.jpeg), "image/gif": .raster(.gif),
        "public.gif": .raster(.gif), "image/webp": .raster(.webp), "public.webp": .raster(.webp),
        "org.webmproject.webp": .raster(.webp), "image/heic": .heic, "image/heif": .heic,
        "public.heic": .heic, "public.heif": .heic,
    ]
    var rasterKind: IOSImageRasterKind? {
        if case let .raster(kd) = self { kd } else { nil }
    }

    static func parse(_ contentType: String) -> Self {
        let tok = contentType.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return map[tok] ?? .other
    }
}

enum IOSImageByteSignature: Equatable, Sendable {
    case raster(IOSImageRasterKind), heic, svg, executable, unknown

    static func sniff(_ data: Data) -> Self {
        let execs: [[UInt8]] = [[0x4D, 0x5A], [0x7F, 0x45, 0x4C, 0x46], [0xFE, 0xED, 0xFA, 0xCE],
                                [0xFE, 0xED, 0xFA, 0xCF], [0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE], [
                                    0x23,
                                    0x21,
                                ]]
        if execs.contains(where: { data.starts(with: $0) }) { return .executable }
        let head = (String(bytes: data.prefix(512).map { $0 < 0x80 ? $0 : 0x20 }, encoding: .ascii) ?? "").lowercased()
        let trim = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if trim.contains("<svg") || (trim.hasPrefix("<?xml") && head.contains("<svg")) { return .svg }
        if data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .raster(.png) }
        if data.starts(with: [0xFF, 0xD8, 0xFF]) { return .raster(.jpeg) }
        if data.starts(with: Data("GIF87a".utf8)) || data.starts(with: Data("GIF89a".utf8)) { return .raster(.gif) }
        if data.count >= 12, data.prefix(4) == Data("RIFF".utf8), data.subdata(in: 8 ..< 12) == Data("WEBP".utf8) {
            return .raster(.webp)
        }
        return hasHEIC(data) ? .heic : .unknown
    }

    private static func hasHEIC(_ data: Data) -> Bool {
        let tag = { (at: Int) -> String in
            at + 4 <= data.count ? (String(bytes: data[at ..< (at + 4)], encoding: .ascii) ?? "") : ""
        }
        guard data.count >= 12, tag(4) == "ftyp" else { return false }
        let boxLen = min(data.count, Int(data.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }))
        guard boxLen >= 12 else { return false }
        let brands = ([8] + stride(from: 16, through: boxLen - 4, by: 4)).map(tag).filter { !$0.isEmpty }
        let heic: Set = ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs", "mif1"]
        guard let major = brands.first, major != "avif", major != "avis" else { return false }
        return brands.contains(where: heic.contains)
    }
}

enum IOSImageFilename {
    static let extMap: [String: IOSImageRasterKind] = [
        "png": .png, "jpg": .jpeg, "jpeg": .jpeg, "gif": .gif, "webp": .webp,
    ]
    static func leaf(_ pref: String) -> String {
        let out = pref.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
        return (out.isEmpty || out == "." || out == "..") ? "image" : out
    }

    static func withExt(_ leaf: String, _ ext: String) -> String {
        let stem = (leaf as NSString).deletingPathExtension
        return "\((stem.isEmpty || stem == ".") ? "image" : stem).\(ext)"
    }
}

struct IOSImagePayloadNormalizer: Sendable {
    let transcoder: any IOSImageRasterTranscoding
    init(transcoder: any IOSImageRasterTranscoding = IOSImageIORasterTranscoder()) {
        self.transcoder = transcoder
    }

    func normalize(bytes: Data, contentType: String, preferredFilename: String) throws -> IOSImageNormalizedPayload {
        guard !bytes.isEmpty else { throw IOSImageNormalizationError.unsupportedType }
        let decl = IOSImageDeclaredType.parse(contentType), leaf = IOSImageFilename.leaf(preferredFilename)
        let ext = (leaf as NSString).pathExtension.lowercased(), maxB = MarkdownImageAssetPolicy.maximumFileSizeBytes
        switch IOSImageByteSignature.sniff(bytes) {
        case .svg, .executable, .unknown: throw IOSImageNormalizationError.unsupportedType
        case .heic: return try normalizeHEIC(bytes: bytes, decl: decl, leaf: leaf, ext: ext, maxB: maxB)
        case let .raster(kd):
            guard decl.rasterKind == kd, ext.isEmpty || IOSImageFilename.extMap[ext] == kd
            else { throw IOSImageNormalizationError.mismatchedRepresentation }
            if Int64(bytes.count) > maxB { throw IOSImageNormalizationError.tooLarge }
            guard IOSImageRasterValidation.isCompleteImage(bytes)
            else { throw IOSImageNormalizationError.unsupportedType }
            let nm = ext.isEmpty ? IOSImageFilename.withExt(leaf, kd == .jpeg ? "jpg" : kd.rawValue) : leaf
            return .init(bytes: bytes, contentType: "image/\(kd.rawValue)", preferredFilename: nm)
        }
    }

    private func normalizeHEIC(bytes: Data, decl: IOSImageDeclaredType, leaf: String, ext: String,
                               maxB: Int64) throws -> IOSImageNormalizedPayload
    {
        guard decl == .heic, ext.isEmpty || ext == "heic" || ext == "heif"
        else { throw IOSImageNormalizationError.mismatchedRepresentation }
        if Int64(bytes.count) > maxB { throw IOSImageNormalizationError.tooLarge }
        guard let out = transcoder.pngData(fromHEIC: bytes),
              case let .raster(kd) = IOSImageByteSignature.sniff(out), kd == .jpeg || kd == .png
        else { throw IOSImageNormalizationError.unsupportedType }
        if Int64(out.count) > maxB { throw IOSImageNormalizationError.tooLarge }
        if !(transcoder is IOSImageIORasterTranscoder), !IOSImageRasterValidation.isCompleteImage(out) {
            throw IOSImageNormalizationError.unsupportedType
        }
        return .init(bytes: out, contentType: "image/\(kd.rawValue)",
                     preferredFilename: IOSImageFilename.withExt(leaf, kd == .jpeg ? "jpg" : kd.rawValue))
    }
}

enum IOSImageInsertionGuard {
    static let undoActionName = "Insert Image"

    static func captureBlock(snapshot sn: IOSSourceEditorSnapshot, destination dest: IOSFileLocation,
                             grant gr: IOSWorkspaceGrant) -> IOSImageInsertionPhase?
    {
        if gr.scope != .directory { return .needsDirectoryGrant }
        if gr.workspaceID != dest.workspaceID || gr.accessGeneration != dest.accessGeneration
            || sn.accessGeneration != gr.accessGeneration { return .failed(.grantChanged) }
        return insertionPath(dest.relativePath) == nil ? .failed(.invalidPath) : editorBlock(sn).map { .refused($0) }
    }

    static func editorBlock(_ sn: IOSSourceEditorSnapshot) -> IOSEditRefusal? {
        !sn.isFocused ? .notFocused : (!sn.canWrite ? .readOnly : (sn.hasMarkedText ? .markedText : nil))
    }

    static func refusal(captured cap: IOSSourceEditorSnapshot,
                        current cur: IOSSourceEditorSnapshot) -> IOSEditRefusal?
    {
        if cur.bindingID != cap.bindingID { return .bindingChanged }
        if cur.revision.documentID != cap.revision.documentID { return .documentChanged }
        if cur.revision.version != cap.revision.version { return .sourceChanged }
        if cur.selectionGeneration != cap.selectionGeneration { return .selectionChanged }
        return cur.accessGeneration != cap.accessGeneration ? .accessChanged : editorBlock(cur)
    }

    static func authorizedEdit(context ctx: IOSImageInsertionContext, relativePath: String) -> IOSAuthorizedEdit? {
        guard let path = insertionPath(relativePath) else { return nil }
        var rep = SmartPaste.imageInsertion(relativePath: path); guard !rep.isEmpty, rep != "![]()" else { return nil }
        let text = ctx.editor.document.text; var rng = ctx.editor.selection
        guard rng.location >= 0, rng.length >= 0 else { return nil }
        let (end, endOver) = rng.location.addingReportingOverflow(rng.length)
        guard !endOver, end <= (text as NSString).length else { return nil }
        if let body = Frontmatter.bodyStart(in: text), rng.location < body.utf16Offset || body.needsLineEnding {
            rng = NSRange(location: body.utf16Offset, length: 0)
            rep = (body.needsLineEnding ? body.lineEnding : "") + rep + body.lineEnding + body.lineEnding
        }
        let (loc, over) = rng.location.addingReportingOverflow((rep as NSString).length)
        guard !over else { return nil }; let ed = ctx.editor, sel = NSRange(location: loc, length: 0)
        let res = MarkdownEditResult(replacementRange: rng, replacementString: rep, newSelection: sel)
        return .init(bindingID: ed.bindingID, baseRevision: ed.revision, selectionGeneration: ed.selectionGeneration,
                     accessGeneration: ed.accessGeneration, result: res, undoActionName: undoActionName)
    }

    static func insertionPath(_ path: String) -> String? {
        guard !path.isEmpty, !path.unicodeScalars.contains(where: { $0.value < 0x20 }),
              !path.hasPrefix("/"), !path.contains("\\"), !path.contains("://") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.isEmpty || parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) ? nil : path
    }
}

@MainActor final class IOSImageInsertionController: IOSImageInsertionControlling {
    private enum OpPhase { case captured, importing, finished }
    private enum AssetTerminal: Sendable { case committed(IOSAssetCommitOutcome), rolledBack(IOSAssetRollbackOutcome) }
    private struct TerminalReq: Sendable {
        var failure: IOSWorkspaceFailure?, refusal: IOSEditRefusal?, cancelled = false
        var applied: IOSDocumentRevision?, commit = false
    }

    private final class OpState {
        var phase: OpPhase = .captured, cancelRequested = false, staged: IOSStagedImageAsset?
        var activeTask: Task<Void, Never>?, terminalTask: Task<AssetTerminal, Never>?
        func cancelled() -> Bool {
            if Task.isCancelled { cancelRequested = true }; return cancelRequested
        }
    }

    private let writer: any IOSWorkspaceAssetWriting, normalizer: IOSImagePayloadNormalizer
    private var operations: [UUID: OpState] = [:]

    init(writer: any IOSWorkspaceAssetWriting, normalizer: IOSImagePayloadNormalizer = IOSImagePayloadNormalizer()) {
        self.writer = writer; self.normalizer = normalizer
    }

    func captureContext(using editor: any IOSSourceEditorControlling, destination: IOSFileLocation,
                        grant: IOSWorkspaceGrant) -> IOSImageInsertionContext?
    {
        guard let sn = editor.captureSnapshot(),
              IOSImageInsertionGuard.captureBlock(snapshot: sn, destination: destination, grant: grant) == nil
        else { return nil }
        let ctx = IOSImageInsertionContext(operationID: UUID(), editor: sn, destination: destination, grant: grant)
        operations[ctx.operationID] = OpState(); return ctx
    }

    func cancel(operationID: UUID) {
        guard let st = operations[operationID] else { return }; st.cancelRequested = true; st.activeTask?.cancel()
    }

    func discardUnstaged(operationID: UUID) {
        guard let st = operations[operationID], st.phase == .captured, st.staged == nil else { return }
        st.cancelRequested = true; st.phase = .finished; operations.removeValue(forKey: operationID)
    }

    func insert(bytes: Data, contentType: String, preferredFilename: String, context ctx: IOSImageInsertionContext,
                using editor: any IOSSourceEditorControlling) async -> IOSImageInsertionOutcome
    {
        guard let st = operations[ctx.operationID], st.phase == .captured else { return .cancelled }
        defer { if st.phase == .finished { operations.removeValue(forKey: ctx.operationID) } }
        st.phase = .importing; if st.cancelled() { st.phase = .finished; return .cancelled }
        let norm = normalizer, pay: IOSImageNormalizedPayload
        do {
            pay = try await Task.detached {
                try norm.normalize(bytes: bytes, contentType: contentType, preferredFilename: preferredFilename)
            }.value
        } catch let err as IOSImageNormalizationError {
            st.phase = .finished
            return st.cancelled() ? .cancelled : .failed(err == .tooLarge ? .tooLarge : .unsupportedType)
        } catch is CancellationError {
            st.phase = .finished; return .cancelled
        } catch { st.phase = .finished; return st.cancelled() ? .cancelled : .failed(.unsupportedType) }
        if st.cancelled() { st.phase = .finished; return .cancelled }
        let (staged, stageFail) = await stageAsset(pay, ctx: ctx, st: st)
        guard let staged else { return stageFail ?? .cancelled }
        return await validateAndApply(staged, ctx: ctx, editor: editor, st: st)
    }

    private func stageAsset(_ pay: IOSImageNormalizedPayload, ctx: IOSImageInsertionContext,
                            st: OpState) async -> (IOSStagedImageAsset?, IOSImageInsertionOutcome?)
    {
        let req = IOSImageAssetRequest(operationID: ctx.operationID, bytes: pay.bytes, contentType: pay.contentType,
                                       preferredFilename: pay.preferredFilename, destination: ctx.destination)
        do {
            let task = Task { [writer] in try await writer.stage(req, grant: ctx.grant) }
            st.activeTask = Task { _ = try? await task.value }; defer { st.activeTask = nil }
            if st.cancelRequested { task.cancel() }
            let staged = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            st.staged = staged; return (staged, nil)
        } catch let fail as IOSAssetStageFailure {
            st.phase = .finished; if case let .retained(rcpt) = fail { return (nil, .retained(rcpt)) }
            if case let .failed(why) = fail { return (nil, .failed(why)) }; return (nil, .cancelled)
        } catch is CancellationError { st.phase = .finished; return (nil, .cancelled) } catch {
            st.phase = .finished; return (nil, st.cancelled() ? .cancelled : .failed(.coordinationFailed))
        }
    }

    private func validateAndApply(_ staged: IOSStagedImageAsset, ctx: IOSImageInsertionContext,
                                  editor: any IOSSourceEditorControlling, st: OpState) async -> IOSImageInsertionOutcome
    {
        if st.cancelled() { return await complete(staged, st: st, req: .init(cancelled: true)) }
        do { try await writer.validate(staged) } catch {
            let req = (st.cancelled() || error is CancellationError) ? TerminalReq(cancelled: true)
                : TerminalReq(failure: (error as? IOSWorkspaceFailure) ?? .coordinationFailed)
            return await complete(staged, st: st, req: req)
        }
        if let rb = preApplyRollback(staged, ctx: ctx, editor: editor, st: st) {
            return await complete(staged, st: st, req: rb)
        }
        guard let edit = IOSImageInsertionGuard.authorizedEdit(context: ctx, relativePath: staged.relativePath)
        else { return await complete(staged, st: st, req: .init(failure: .invalidPath)) }
        switch editor.apply(edit) {
        case let .applied(rev): return await complete(staged, st: st, req: .init(applied: rev, commit: true))
        case let .refused(why): return await complete(staged, st: st, req: .init(refusal: why))
        }
    }

    private func preApplyRollback(_ staged: IOSStagedImageAsset, ctx: IOSImageInsertionContext,
                                  editor: any IOSSourceEditorControlling, st: OpState) -> TerminalReq?
    {
        if st.cancelled() { return .init(cancelled: true) }
        let snap = editor.captureSnapshot()
        if st.cancelled() { return .init(cancelled: true) }
        guard let cur = snap else { return .init(refusal: .unavailable) }
        if let ref = IOSImageInsertionGuard.refusal(captured: ctx.editor, current: cur) { return .init(refusal: ref) }
        if staged.operationID != ctx.operationID { return .init(failure: .indeterminate) }
        let ok = staged.targetLocation.workspaceID == ctx.destination.workspaceID
            && staged.targetLocation.workspaceID == ctx.grant.workspaceID
            && staged.accessGeneration == ctx.destination.accessGeneration
            && staged.accessGeneration == ctx.grant.accessGeneration
        return ok ? nil : .init(failure: .grantChanged)
    }

    private func complete(_ asset: IOSStagedImageAsset, st: OpState,
                          req: TerminalReq) async -> IOSImageInsertionOutcome
    {
        let term: AssetTerminal
        if let existing = st.terminalTask { term = await existing.value } else {
            let wr = writer
            let task = Task.detached {
                req.commit ? await AssetTerminal.committed(wr.commit(asset)) : await .rolledBack(wr.rollback(asset))
            }
            st.terminalTask = task; st.phase = .finished; term = await task.value
        }
        switch term {
        case let .committed(own): return req.applied.map { .inserted($0, ownership: own) } ?? .failed(.indeterminate)
        case .rolledBack(.removed):
            if let rev = req.applied {
                let rcpt = IOSAssetRecoveryReceipt(operationID: asset.operationID, targetLocation: asset.targetLocation,
                                                   ownershipToken: asset.ownershipToken, reason: .indeterminate)
                return .inserted(rev, ownership: .retained(rcpt))
            }
            return req.refusal.map { .refused($0) } ?? req.failure.map { .failed($0) }
                ?? (req.cancelled ? .cancelled : .failed(.indeterminate))
        case let .rolledBack(.retained(rcpt)):
            return req.applied.map { .inserted($0, ownership: .retained(rcpt)) } ?? .retained(rcpt)
        }
    }
}
