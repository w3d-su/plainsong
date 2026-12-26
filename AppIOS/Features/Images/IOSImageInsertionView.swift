import PhotosUI
import SwiftUI

/// Entry points for one image. Lane 10 places this view; lane 13 supplies the real writer and editor.
struct IOSImageInsertionView: View {
    @ObservedObject var session: IOSImageInsertionSession

    @State private var showPhotos = false
    @State private var filesPick: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button("Photos") { presentPhotos() }
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Insert photo from library")
                    .disabled(isBusy)
                Button("Files") { presentFiles() }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Insert image from Files")
                    .disabled(isBusy)
            }
            .accessibilityElement(children: .contain)
            status
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .sheet(isPresented: $showPhotos, onDismiss: session.pickerDismissed) {
            IOSImagePhotoPicker { results in
                handlePhotos(results)
                showPhotos = false
            }
        }
        .background {
            IOSImageFilePicker(operationID: filesPick) { operationID, urls in
                if filesPick == operationID {
                    filesPick = nil
                }
                handleFiles(urls, operationID: operationID)
            }
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var status: some View {
        switch session.phase {
        case .needsDirectoryGrant:
            VStack(alignment: .leading, spacing: 8) {
                Text(IOSImageInsertionMessages.needsDirectoryGrant())
                Button("Choose Folder", action: chooseFolder)
                    .buttonStyle(.borderedProminent)
                    .frame(minHeight: 44)
                    .accessibilityLabel("Choose folder before inserting an image")
            }
        case .importing:
            Text("Saving image…")
        case let .retained(relativePath):
            Text(IOSImageInsertionMessages.recovery(relativePath: relativePath))
        case .inserted(_, true):
            Text("Image inserted. The saved file stays in place if you undo the text.")
        case .inserted:
            Text("Image inserted.")
        case .failed:
            Text("The image was not inserted. The document was not changed.")
        case .refused:
            Text("The image was not inserted. The document was not changed.")
        case .cancelled, .idle, .picking:
            EmptyView()
        }
    }

    private var isBusy: Bool {
        if filesPick != nil {
            return true
        }
        if case .importing = session.phase {
            return true
        }
        return false
    }

    private func presentPhotos() {
        guard session.preparePicker() != nil else { return }
        showPhotos = true
    }

    private func presentFiles() {
        guard let context = session.preparePicker() else { return }
        filesPick = context.operationID
    }

    private func chooseFolder() {
        session.requestDirectoryGrant()
    }

    private func handlePhotos(_ results: [PHPickerResult]) {
        guard let result = results.first, let context = session.beginImport() else {
            session.pickerDismissed()
            return
        }
        session.trackImportTask(Task { @MainActor in
            let loaded = await IOSImagePhotoPayloadLoader.load(result)
            await session.finishImport(loaded, context: context)
        })
    }

    private func handleFiles(_ urls: [URL], operationID: UUID) {
        guard let url = urls.first, let context = session.beginImport(operationID: operationID) else {
            session.cancelFilesPicker(operationID: operationID)
            return
        }
        session.trackImportTask(Task { @MainActor in
            let loaded = await IOSImagePickedFileBytes.load(url: url)
            await session.finishImport(loaded, context: context)
        })
    }
}
