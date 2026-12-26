import Foundation
import MarkdownCore
import PhotosUI
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

struct IOSImagePhotoPicker: UIViewControllerRepresentable {
    let onResults: ([PHPickerResult]) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        // The default picker returns the selected image without opening
        // PHPhotoLibrary, so presentation does not require photo-library permission.
        var configuration = PHPickerConfiguration()
        configuration.selectionLimit = 1
        configuration.filter = .images
        // Keep the original HEIC payload. This lane transcodes and then checks the PNG bytes.
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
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

/// The picker dismisses itself. Keep its delegate on the parent sheet rather
/// than in a SwiftUI sheet that can be recreated during UIKit's dismissal.
struct IOSImageFilePicker: UIViewControllerRepresentable {
    let operationID: UUID?
    let onURLs: (UUID, [URL]) -> Void

    func makeUIViewController(context _: Context) -> Host {
        Host()
    }

    func updateUIViewController(_ host: Host, context _: Context) {
        guard let operationID else { return }
        host.presentPicker(operationID: operationID, onURLs: onURLs)
    }

    final class Host: UIViewController, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private static let contentTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .heif]
        private var lastRequest: UUID?
        private var pendingRequest: (operationID: UUID, onURLs: (UUID, [URL]) -> Void)?
        private var picker: UIDocumentPickerViewController?
        private var onURLs: ((UUID, [URL]) -> Void)?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            presentPendingIfReady()
        }

        func presentPicker(operationID: UUID, onURLs: @escaping (UUID, [URL]) -> Void) {
            guard lastRequest != operationID, picker == nil else { return }
            guard viewIfLoaded?.window != nil else {
                pendingRequest = (operationID, onURLs)
                return
            }
            pendingRequest = nil
            lastRequest = operationID
            self.onURLs = onURLs
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: Self.contentTypes, asCopy: true)
            picker.allowsMultipleSelection = false
            picker.delegate = self
            picker.modalPresentationStyle = .formSheet
            picker.presentationController?.delegate = self
            self.picker = picker
            present(picker, animated: true)
        }

        private func presentPendingIfReady() {
            guard let pending = pendingRequest, viewIfLoaded?.window != nil else { return }
            pendingRequest = nil
            presentPicker(operationID: pending.operationID, onURLs: pending.onURLs)
        }

        func documentPicker(_ picker: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            deliver(urls, from: picker)
        }

        func documentPickerWasCancelled(_ picker: UIDocumentPickerViewController) {
            deliver([], from: picker)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            deliver([], from: presentationController.presentedViewController)
        }

        private func deliver(_ urls: [URL], from controller: UIViewController) {
            guard controller === picker, let lastRequest, let onURLs else { return }
            picker = nil
            self.onURLs = nil
            onURLs(lastRequest, urls)
        }
    }
}

enum IOSImagePhotoPayloadLoader {
    @MainActor
    static func load(_ result: PHPickerResult) async -> Result<IOSImagePickedPayload, IOSImagePickFailure> {
        let provider = result.itemProvider
        guard let identifier = preferredIdentifier(in: provider) else {
            return .failure(.unsupportedType)
        }
        do {
            let data = try await dataRepresentation(provider, identifier: identifier)
            return .success(
                payload(
                    bytes: data,
                    contentType: mimeType(for: identifier),
                    preferredFilename: filename(provider, identifier: identifier)
                )
            )
        } catch {
            return .failure(.unavailable)
        }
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
                bytes: bytes,
                contentType: kind.mimeType,
                preferredFilename: IOSImageFilename.ensuringExtension(leaf, kind: kind)
            )
        case .heic:
            return IOSImagePickedPayload(
                bytes: bytes,
                contentType: "image/heic",
                preferredFilename: IOSImageFilename.isHEICLeaf(leaf)
                    ? leaf
                    : IOSImageFilename.replacingExtension(leaf, with: "heic")
            )
        case .svg, .executable, .unknown:
            return IOSImagePickedPayload(bytes: bytes, contentType: contentType, preferredFilename: leaf)
        }
    }

    private static func preferredIdentifier(in provider: NSItemProvider) -> String? {
        let registered = provider.registeredTypeIdentifiers
        let preferred = [
            UTType.heic.identifier,
            UTType.heif.identifier,
            UTType.png.identifier,
            UTType.jpeg.identifier,
            UTType.gif.identifier,
            UTType.webP.identifier,
        ]
        if let match = preferred.first(where: registered.contains) {
            return match
        }
        if registered.contains(UTType.image.identifier) {
            return UTType.image.identifier
        }
        return nil
    }

    @MainActor
    private static func dataRepresentation(_ provider: NSItemProvider, identifier: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
                let shouldResume = resumed.withLock { already -> Bool in
                    guard !already else { return false }
                    already = true
                    return true
                }
                guard shouldResume else { return }
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: CocoaError(.fileReadUnknown))
                }
            }
        }
    }

    private static func mimeType(for identifier: String) -> String {
        UTType(identifier)?.preferredMIMEType ?? identifier
    }

    private static func filename(_ provider: NSItemProvider, identifier: String) -> String {
        let suggested = provider.suggestedName ?? "image"
        let leaf = IOSImageFilename.leaf(suggested)
        if !(leaf as NSString).pathExtension.isEmpty {
            return leaf
        }
        let ext = UTType(identifier)?.preferredFilenameExtension ?? "img"
        return "\(leaf).\(ext)"
    }
}

enum IOSImagePickedFileBytes {
    /// Reads the document picker's temporary copy with a strict byte ceiling.
    /// It does not write the workspace asset.
    static func load(url: URL) async -> Result<IOSImagePickedPayload, IOSImagePickFailure> {
        await Task.detached {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let limit = Int(MarkdownImageAssetPolicy.maximumFileSizeBytes)
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               Int64(size) > MarkdownImageAssetPolicy.maximumFileSizeBytes
            {
                return .failure(.tooLarge)
            }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: limit + 1) ?? Data()
                if bytes.count > limit {
                    return .failure(.tooLarge)
                }
                let ext = url.pathExtension
                let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? ""
                return .success(
                    IOSImagePickedPayload(
                        bytes: bytes,
                        contentType: mime,
                        preferredFilename: url.lastPathComponent
                    )
                )
            } catch {
                return .failure(.unavailable)
            }
        }.value
    }
}
