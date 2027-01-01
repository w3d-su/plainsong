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

struct IOSImagePickedPayload: Sendable, Equatable {
    let bytes: Data
    let contentType: String
    let preferredFilename: String
}

enum IOSImagePickFailure: Error, Equatable, Sendable {
    case unsupportedType, tooLarge, unavailable
    var workspaceFailure: IOSWorkspaceFailure {
        switch self {
        case .unsupportedType: .unsupportedType
        case .tooLarge: .tooLarge
        case .unavailable: .unavailable
        }
    }
}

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

/// Picker-facing flow. It captures once, then either inserts or discards that same operation.
@MainActor
final class IOSImageInsertionSession: ObservableObject {
    @Published private(set) var phase: IOSImageInsertionPhase = .idle

    private let controller: IOSImageInsertionController
    private let editor: any IOSSourceEditorControlling
    private let destination: IOSFileLocation
    private let grant: IOSWorkspaceGrant
    private let onRequestDirectoryGrant: () -> Void
    private var inFlight: IOSImageInsertionContext?
    private var loadTask: Task<Void, Never>?
    private var importing = false
    private var finishing = false

    init(
        controller: IOSImageInsertionController, editor: any IOSSourceEditorControlling,
        destination: IOSFileLocation, grant: IOSWorkspaceGrant,
        onRequestDirectoryGrant: @escaping () -> Void = {}
    ) {
        self.controller = controller
        self.editor = editor
        self.destination = destination
        self.grant = grant
        self.onRequestDirectoryGrant = onRequestDirectoryGrant
    }

    func preparePicker() -> IOSImageInsertionContext? {
        guard !importing, inFlight == nil else { return nil }
        guard let snapshot = editor.captureSnapshot() else {
            phase = .failed(.unavailable)
            return nil
        }
        if let block = IOSImageInsertionGuard.captureBlock(snapshot: snapshot, destination: destination, grant: grant) {
            switch block {
            case .needsDirectoryGrant: phase = .needsDirectoryGrant
            case let .editorUnavailable(refusal): phase = .refused(refusal)
            case let .destinationInvalid(failure): phase = .failed(failure)
            }
            return nil
        }
        guard let context = controller.captureContext(using: editor, destination: destination, grant: grant) else {
            phase = .failed(.unavailable)
            return nil
        }
        inFlight = context
        phase = .picking(context.operationID)
        return context
    }

    func requestDirectoryGrant() {
        phase = .needsDirectoryGrant
        onRequestDirectoryGrant()
    }

    func beginImport(operationID: UUID? = nil) -> IOSImageInsertionContext? {
        guard !importing, let inFlight, case .picking = phase else { return nil }
        if let operationID, inFlight.operationID != operationID { return nil }
        importing = true
        phase = .importing(inFlight.operationID)
        return inFlight
    }

    func pickerDismissed() {
        abandonPicking()
    }

    func cancelFilesPicker(operationID: UUID) {
        if inFlight?.operationID == operationID { abandonPicking() }
    }

    func trackImportTask(_ task: Task<Void, Never>) {
        loadTask?.cancel()
        loadTask = task
    }

    func teardown() {
        loadTask?.cancel()
        loadTask = nil
        guard let inFlight else { return }
        controller.cancel(operationID: inFlight.operationID)
        abandonPicking()
    }

    func finishImport(
        _ result: Result<IOSImagePickedPayload, IOSImagePickFailure>,
        context: IOSImageInsertionContext
    ) async {
        guard !finishing, importing, inFlight?.operationID == context.operationID else { return }
        finishing = true
        defer {
            finishing = false
            importing = false
            loadTask = nil
            if inFlight?.operationID == context.operationID { inFlight = nil }
        }
        let outcome: IOSImageInsertionOutcome
        switch result {
        case let .failure(failure):
            controller.discardUnstaged(operationID: context.operationID)
            outcome = .failed(failure.workspaceFailure)
        case let .success(payload):
            outcome = await controller.insert(
                bytes: payload.bytes, contentType: payload.contentType,
                preferredFilename: payload.preferredFilename, context: context, using: editor
            )
        }
        switch outcome {
        case let .inserted(rev, ownership):
            let retained = if case .retained = ownership { true } else { false }
            phase = .inserted(rev, ownershipRetained: retained)
        case let .refused(reason): phase = .refused(reason)
        case let .failed(reason): phase = .failed(reason)
        case let .retained(receipt): phase = .retained(relativePath: receipt.targetLocation.relativePath)
        case .cancelled: phase = .cancelled
        }
    }

    private func abandonPicking() {
        guard let inFlight, case .picking = phase else { return }
        controller.discardUnstaged(operationID: inFlight.operationID)
        self.inFlight = nil
        phase = .cancelled
    }
}

private struct IOSImageFilePickRequest: Identifiable { let id: UUID }

/// Entry points for one image. Lane 10 places this view; lane 13 supplies the real writer and editor.
struct IOSImageInsertionView: View {
    private static let imageTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .heif]
    @ObservedObject var session: IOSImageInsertionSession
    @State private var showPhotos = false
    @State private var filesPick: IOSImageFilePickRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button("Photos") { if session.preparePicker() != nil { showPhotos = true } }
                    .buttonStyle(.borderedProminent).frame(minHeight: 44)
                    .accessibilityLabel("Insert photo from library").disabled(isBusy)
                Button("Files") {
                    if let ctx = session.preparePicker() { filesPick = IOSImageFilePickRequest(id: ctx.operationID) }
                }
                .buttonStyle(.bordered).frame(minHeight: 44)
                .accessibilityLabel("Insert image from Files").disabled(isBusy)
            }
            .accessibilityElement(children: .contain)
            status.font(.body).fixedSize(horizontal: false, vertical: true)
        }
        .sheet(isPresented: $showPhotos, onDismiss: session.pickerDismissed) {
            IOSImagePhotoPicker { results in
                handlePhotos(results)
                showPhotos = false
            }
        }
        .sheet(item: $filesPick) { request in
            IOSProductionDocumentPicker(contentTypes: Self.imageTypes, asCopy: true) { urls in
                if filesPick?.id == request.id { filesPick = nil }
                handleFiles(urls, operationID: request.id)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch session.phase {
        case .needsDirectoryGrant:
            VStack(alignment: .leading, spacing: 8) {
                Text(IOSImageInsertionMessages.needsDirectoryGrant())
                Button("Choose Folder", action: session.requestDirectoryGrant)
                    .buttonStyle(.borderedProminent).frame(minHeight: 44)
                    .accessibilityLabel("Choose folder before inserting an image")
            }
        case .importing: Text("Saving image…")
        case let .retained(path): Text(IOSImageInsertionMessages.recovery(relativePath: path))
        case .inserted(_, true): Text("Image inserted. The saved file stays in place if you undo the text.")
        case .inserted: Text("Image inserted.")
        case .failed, .refused: Text("The image was not inserted. The document was not changed.")
        case .cancelled, .idle, .picking: EmptyView()
        }
    }

    private var isBusy: Bool {
        if filesPick != nil { return true }
        if case .importing = session.phase { return true }
        return false
    }

    private func handlePhotos(_ results: [PHPickerResult]) {
        guard let result = results.first, let context = session.beginImport() else {
            session.pickerDismissed()
            return
        }
        session.trackImportTask(Task { @MainActor in
            await session.finishImport(IOSImagePhotoPayloadLoader.load(result), context: context)
        })
    }

    private func handleFiles(_ urls: [URL], operationID: UUID) {
        guard let url = urls.first, let context = session.beginImport(operationID: operationID) else {
            session.cancelFilesPicker(operationID: operationID)
            return
        }
        session.trackImportTask(Task { @MainActor in
            await session.finishImport(IOSImagePickedFileBytes.load(url: url), context: context)
        })
    }
}

struct IOSImagePhotoPicker: UIViewControllerRepresentable {
    let onResults: ([PHPickerResult]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.selectionLimit = 1
        config.filter = .images
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: PHPickerViewController, context _: Context) {}
    func makeCoordinator() -> Coordinator {
        Coordinator(onResults: onResults)
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onResults: ([PHPickerResult]) -> Void
        private var delivered = false
        init(onResults: @escaping ([PHPickerResult]) -> Void) {
            self.onResults = onResults
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !delivered else { return }
            delivered = true
            onResults(results)
            picker.dismiss(animated: true)
        }
    }
}

enum IOSImagePhotoPayloadLoader {
    @MainActor
    static func load(_ result: PHPickerResult) async -> Result<IOSImagePickedPayload, IOSImagePickFailure> {
        let provider = result.itemProvider
        let registered = provider.registeredTypeIdentifiers
        let preferred = [UTType.heic, .heif, .png, .jpeg, .gif, .webP].map(\.identifier)
        guard let id = preferred.first(where: registered.contains)
            ?? (registered.contains(UTType.image.identifier) ? UTType.image.identifier : nil)
        else { return .failure(.unsupportedType) }
        do {
            let data: Data = try await withCheckedThrowingContinuation { continuation in
                let resumed = Mutex(false)
                provider.loadDataRepresentation(forTypeIdentifier: id) { data, _ in
                    guard resumed.withLock({
                        let ok = !$0
                        $0 = true
                        return ok }) else { return }
                    if let data {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: CocoaError(.fileReadUnknown))
                    }
                }
            }
            let suggested = IOSImageFilename.leaf(provider.suggestedName ?? "image")
            let name = (suggested as NSString).pathExtension.isEmpty
                ? "\(suggested).\(UTType(id)?.preferredFilenameExtension ?? "img")" : suggested
            return .success(payload(
                bytes: data, contentType: UTType(id)?.preferredMIMEType ?? id, preferredFilename: name
            ))
        } catch { return .failure(.unavailable) }
    }

    /// Photos does not declare what it hands over: an item registered only as
    /// `public.image`, or one whose suggested name keeps the original `.HEIC` while the
    /// bytes are the JPEG rendition, would be refused as a mismatched representation.
    /// The bytes decide the type and extension here; the normalizer still validates them.
    static func payload(bytes: Data, contentType: String, preferredFilename: String) -> IOSImagePickedPayload {
        let leaf = IOSImageFilename.leaf(preferredFilename)
        switch IOSImageByteSignature.sniff(bytes) {
        case let .raster(kind):
            return IOSImagePickedPayload(
                bytes: bytes, contentType: kind.mimeType,
                preferredFilename: IOSImageFilename.ensuringExtension(leaf, kind: kind)
            )
        case .heic:
            return IOSImagePickedPayload(
                bytes: bytes, contentType: "image/heic",
                preferredFilename: IOSImageFilename.isHEICLeaf(leaf)
                    ? leaf : IOSImageFilename.replacingExtension(leaf, with: "heic")
            )
        case .svg, .executable, .unknown:
            return IOSImagePickedPayload(bytes: bytes, contentType: contentType, preferredFilename: leaf)
        }
    }
}

enum IOSImagePickedFileBytes {
    /// Reads the document picker's temporary copy. It does not write the workspace asset.
    static func load(url: URL) async -> Result<IOSImagePickedPayload, IOSImagePickFailure> {
        await Task.detached {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let limit = Int(MarkdownImageAssetPolicy.maximumFileSizeBytes)
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               Int64(size) > MarkdownImageAssetPolicy.maximumFileSizeBytes { return .failure(.tooLarge) }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: limit + 1) ?? Data()
                if bytes.count > limit { return .failure(.tooLarge) }
                let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? ""
                return .success(IOSImagePickedPayload(
                    bytes: bytes, contentType: mime, preferredFilename: url.lastPathComponent
                ))
            } catch { return .failure(.unavailable) }
        }.value
    }
}
