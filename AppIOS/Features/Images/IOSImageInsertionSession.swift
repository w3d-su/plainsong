import Combine
import EditorKitIOS
import Foundation
import MarkdownCore
import PhotosUI
import SwiftUI
import Synchronization
import UniformTypeIdentifiers
import WorkspaceCore
import WorkspaceKitIOS

struct IOSImagePickedPayload: Sendable, Equatable { let bytes: Data, contentType: String, preferredFilename: String }

enum IOSImageInsertionPhase: Equatable {
    case idle, needsDirectoryGrant, picking(UUID), importing(UUID)
    case inserted(IOSDocumentRevision, ownershipRetained: Bool)
    case refused(IOSEditRefusal), failed(IOSWorkspaceFailure), retained(relativePath: String), cancelled
}

enum IOSImageInsertionMessages {
    static func needsDirectoryGrant() -> String {
        "Choose a folder before inserting an image. Nothing was saved and the document was not changed."
    }

    static func recovery(relativePath: String) -> String {
        "The image was saved but not inserted. Relative path: \(relativePath). The file was not deleted."
    }
}

@MainActor final class IOSImageInsertionSession: ObservableObject {
    fileprivate typealias LoadResult = Result<IOSImagePickedPayload, IOSWorkspaceFailure>
    @Published private(set) var phase: IOSImageInsertionPhase = .idle
    private let controller: IOSImageInsertionController, editor: any IOSSourceEditorControlling
    private let destination: IOSFileLocation, grant: IOSWorkspaceGrant, onRequestDirectoryGrant: () -> Void
    private var inFlight: IOSImageInsertionContext?, importing = false, finishing = false, loadTask: Task<Void, Never>?

    init(controller: IOSImageInsertionController, editor: any IOSSourceEditorControlling,
         destination: IOSFileLocation, grant: IOSWorkspaceGrant, onRequestDirectoryGrant: @escaping () -> Void = {})
    {
        self.controller = controller; self.editor = editor; self.destination = destination
        self.grant = grant; self.onRequestDirectoryGrant = onRequestDirectoryGrant
    }

    func preparePicker() -> IOSImageInsertionContext? {
        guard !importing, inFlight == nil else { return nil }
        guard let sn = editor.captureSnapshot() else { phase = .failed(.unavailable); return nil }
        if let blk = IOSImageInsertionGuard.captureBlock(snapshot: sn, destination: destination, grant: grant) {
            phase = blk; return nil
        }
        guard let ctx = controller.captureContext(using: editor, destination: destination, grant: grant) else {
            phase = .failed(.unavailable); return nil
        }
        inFlight = ctx; phase = .picking(ctx.operationID); return ctx
    }

    func requestDirectoryGrant() {
        phase = .needsDirectoryGrant; onRequestDirectoryGrant()
    }

    func beginImport(operationID: UUID? = nil) -> IOSImageInsertionContext? {
        guard !importing, let inFlight, case .picking = phase else { return nil }
        if let operationID, inFlight.operationID != operationID { return nil }
        importing = true; phase = .importing(inFlight.operationID); return inFlight
    }

    func pickerDismissed() {
        guard let inFlight, case .picking = phase else { return }
        controller.discardUnstaged(operationID: inFlight.operationID); self.inFlight = nil; phase = .cancelled
    }

    func cancelFilesPicker(operationID: UUID) {
        if inFlight?.operationID == operationID { pickerDismissed() }
    }

    func teardown() {
        loadTask?.cancel(); loadTask = nil
        guard let inFlight else { return }; controller.cancel(operationID: inFlight.operationID); pickerDismissed()
    }

    fileprivate func startLoad(_ ctx: IOSImageInsertionContext, _ load: @escaping @MainActor () async -> LoadResult) {
        loadTask?.cancel(); loadTask = Task { @MainActor in await finishImport(load(), context: ctx) }
    }

    func finishImport(_ result: Result<IOSImagePickedPayload, IOSWorkspaceFailure>,
                      context ctx: IOSImageInsertionContext) async
    {
        guard !finishing, importing, inFlight?.operationID == ctx.operationID else { return }; finishing = true
        defer {
            finishing = false; importing = false; loadTask = nil
            if inFlight?.operationID == ctx.operationID { inFlight = nil }
        }
        let out: IOSImageInsertionOutcome
        switch result {
        case let .failure(fail): controller.discardUnstaged(operationID: ctx.operationID); out = .failed(fail)
        case let .success(pay):
            out = await controller.insert(bytes: pay.bytes, contentType: pay.contentType,
                                          preferredFilename: pay.preferredFilename, context: ctx, using: editor)
        }
        switch out {
        case let .inserted(rev, own):
            phase = .inserted(rev, ownershipRetained: { if case .retained = own { true } else { false } }())
        case let .refused(why): phase = .refused(why)
        case let .failed(why): phase = .failed(why)
        case let .retained(rcpt): phase = .retained(relativePath: rcpt.targetLocation.relativePath)
        case .cancelled: phase = .cancelled
        }
    }
}

private struct IOSImageFilePickRequest: Identifiable { let id: UUID }

struct IOSImageInsertionView: View {
    private static let imageTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .heif]
    @ObservedObject var session: IOSImageInsertionSession
    @State private var showPhotos = false
    @State private var filesPick: IOSImageFilePickRequest?

    var body: some View {
        let busy = filesPick != nil || { if case .importing = session.phase { true } else { false } }()
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                iosBtn("Photos", prominent: true) { if session.preparePicker() != nil { showPhotos = true } }
                    .accessibilityLabel("Insert photo from library").disabled(busy)
                iosBtn("Files") { if let ctx = session.preparePicker() { filesPick = .init(id: ctx.operationID) } }
                    .accessibilityLabel("Insert image from Files").disabled(busy)
            }.accessibilityElement(children: .contain)
            Group {
                switch session.phase {
                case .needsDirectoryGrant:
                    VStack(alignment: .leading, spacing: 8) {
                        Text(IOSImageInsertionMessages.needsDirectoryGrant())
                        iosBtn("Choose Folder", prominent: true, session.requestDirectoryGrant)
                            .accessibilityLabel("Choose folder before inserting an image")
                    }
                case .importing: Text("Saving image…")
                case let .retained(path): Text(IOSImageInsertionMessages.recovery(relativePath: path))
                case .inserted(_, true): Text("Image inserted. The saved file stays in place if you undo the text.")
                case .inserted: Text("Image inserted.")
                case .failed, .refused: Text("The image was not inserted. The document was not changed.")
                case .cancelled, .idle, .picking: EmptyView()
                }
            }.font(.body).iosWrap()
        }.sheet(isPresented: $showPhotos, onDismiss: session.pickerDismissed, content: {
            IOSImagePhotoPicker { results in
                showPhotos = false
                guard let res = results.first,
                      let ctx = session.beginImport() else { session.pickerDismissed(); return }
                session.startLoad(ctx) { await IOSImagePhotoPayloadLoader.load(res) }
            }
        }).sheet(item: $filesPick) { req in
            IOSProductionDocumentPicker(contentTypes: Self.imageTypes, asCopy: true) { urls in
                if filesPick?.id == req.id { filesPick = nil }
                guard let url = urls.first, let ctx = session.beginImport(operationID: req.id) else {
                    session.cancelFilesPicker(operationID: req.id); return
                }
                session.startLoad(ctx) { await IOSImagePickedFileBytes.load(url: url) }
            }
        }
    }
}

struct IOSImagePhotoPicker: UIViewControllerRepresentable {
    let onResults: ([PHPickerResult]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var cfg = PHPickerConfiguration(); cfg.selectionLimit = 1; cfg.filter = .images
        cfg.preferredAssetRepresentationMode = .current
        let pk = PHPickerViewController(configuration: cfg); pk.delegate = context.coordinator; return pk
    }

    func updateUIViewController(_: PHPickerViewController, context _: Context) {}
    func makeCoordinator() -> Coordinator {
        Coordinator(onResults: onResults)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onResults: ([PHPickerResult]) -> Void; private var delivered = false
        init(onResults: @escaping ([PHPickerResult]) -> Void) {
            self.onResults = onResults
        }

        func picker(_ pk: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !delivered else { return }; delivered = true; onResults(results); pk.dismiss(animated: true)
        }
    }
}

enum IOSImagePhotoPayloadLoader {
    @MainActor static func load(_ result: PHPickerResult) async -> Result<IOSImagePickedPayload, IOSWorkspaceFailure> {
        let prov = result.itemProvider, reg = prov.registeredTypeIdentifiers
        let pref = [UTType.heic, .heif, .png, .jpeg, .gif, .webP].map(\.identifier)
        guard let id = pref.first(where: reg.contains)
            ?? (reg.contains(UTType.image.identifier) ? UTType.image.identifier : nil)
        else { return .failure(.unsupportedType) }
        do {
            let data: Data = try await withCheckedThrowingContinuation { cont in
                let done = Mutex(false)
                prov.loadDataRepresentation(forTypeIdentifier: id) { data, _ in
                    guard done.withLock({ let ok = !$0; $0 = true; return ok }) else { return }
                    if let data { cont.resume(returning: data) } else {
                        cont.resume(throwing: CocoaError(.fileReadUnknown))
                    }
                }
            }
            let sug = IOSImageFilename.leaf(prov.suggestedName ?? "image"), ut = UTType(id)
            let nm = (sug as NSString).pathExtension.isEmpty ? "\(sug).\(ut?.preferredFilenameExtension ?? "img")" : sug
            return .success(payload(bytes: data, contentType: ut?.preferredMIMEType ?? id, preferredFilename: nm))
        } catch { return .failure(.unavailable) }
    }

    static func payload(bytes: Data, contentType: String, preferredFilename: String) -> IOSImagePickedPayload {
        let leaf = IOSImageFilename.leaf(preferredFilename), ext = (leaf as NSString).pathExtension.lowercased()
        switch IOSImageByteSignature.sniff(bytes) {
        case let .raster(kd):
            let nm = (!ext.isEmpty && IOSImageFilename.extMap[ext] == kd)
                ? leaf : IOSImageFilename.withExt(leaf, kd == .jpeg ? "jpg" : kd.rawValue)
            return .init(bytes: bytes, contentType: "image/\(kd.rawValue)", preferredFilename: nm)
        case .heic:
            let nm = (ext.isEmpty || ext == "heic" || ext == "heif") ? leaf : IOSImageFilename.withExt(leaf, "heic")
            return .init(bytes: bytes, contentType: "image/heic", preferredFilename: nm)
        case .svg, .executable, .unknown: return .init(bytes: bytes, contentType: contentType, preferredFilename: leaf)
        }
    }
}

enum IOSImagePickedFileBytes {
    static func load(url: URL) async -> Result<IOSImagePickedPayload, IOSWorkspaceFailure> {
        await Task.detached {
            let acc = url.startAccessingSecurityScopedResource()
            defer { if acc { url.stopAccessingSecurityScopedResource() } }
            let lim = Int(MarkdownImageAssetPolicy.maximumFileSizeBytes)
            if let sz = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               Int64(sz) > MarkdownImageAssetPolicy.maximumFileSizeBytes { return .failure(.tooLarge) }
            do {
                let hdl = try FileHandle(forReadingFrom: url); defer { try? hdl.close() }
                let bytes = try hdl.read(upToCount: lim + 1) ?? Data()
                if bytes.count > lim { return .failure(.tooLarge) }
                let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? ""
                return .success(.init(bytes: bytes, contentType: mime, preferredFilename: url.lastPathComponent))
            } catch { return .failure(.unavailable) }
        }.value
    }
}
