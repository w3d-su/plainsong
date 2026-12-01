import Foundation

extension IOSUIDocumentStore {
    /// Coordinated reads an open makes for provider change notices before it publishes.
    static let maximumOpeningReadbacks = 3

    /// A provider can report changes after capturing its open snapshot. Read each notified
    /// change before publishing the first editable session or waking another opener, up to
    /// `maximumOpeningReadbacks`: a provider that keeps reporting changes (another device
    /// or tool writing the file) must not hold the open forever. A notice still unread then
    /// starts an ordinary observation, whose barrier keeps the published session read-only
    /// until a later read matches or the editor installs it.
    /// A failed readback keeps the last verified bytes as an untouched snapshot. Created
    /// bytes count: create returns only after writing them, and a restored draft keeps its record.
    func finishOpeningSession(
        _ entry: IOSDocumentEntry, initialText: String
    ) async throws -> IOSDocumentHandle {
        var text = initialText
        var readbacks = 0
        while entry.hasDeferredExternalChange, !entry.fenced, readbacks < Self.maximumOpeningReadbacks,
              guardCurrentAuthority(entry, generation: entry.accessGeneration)
        {
            try Task.checkCancellation()
            readbacks += 1
            entry.hasDeferredExternalChange = false
            do {
                let read = try await coordinatedAccess.read(
                    entry.location, lease: entry.lease, operationID: UUID(), maximumByteCount: maximumExternalBytes
                )
                guard !entry.fenced else { break }
                guard let latest = IOSDocumentTextCodec.decode(read.data) else {
                    throw IOSDocumentFailure.access(.unsupportedType)
                }
                text = latest
            } catch {
                if !entry.fenced {
                    let failure = (mapped(error) as? IOSDocumentFailure) ?? .unavailable
                    fenceUnavailable(entry, failure, openingReadbackFailed: !failure.provesMissingFile)
                }
            }
        }
        try Task.checkCancellation()
        guard guardCurrentAuthority(entry, generation: entry.accessGeneration) else {
            throw IOSDocumentFailure.documentChanged
        }
        installSession(entry, text: text, canWrite: entry.allowsProviderWrite && !entry.lease.isReleased)
        startObservationAfterOpening(entry)
        entry.deferredOpeningWritableNotice = false
        guard let handle = entry.handle() else { throw IOSDocumentFailure.unavailable }
        finishOpen(entry, result: .success(handle))
        return handle
    }

    /// An untouched snapshot verifies a queued change or writable notice once it is published.
    /// Otherwise only a notice the readback limit left unread needs an observation. That read
    /// still verifies the open: if it fails before anything else fences the session or changes
    /// it, the snapshot is an untouched opening snapshot that a later matching read restores.
    private func startObservationAfterOpening(_ entry: IOSDocumentEntry) {
        guard entry.externalToken == nil else { return }
        if entry.isUntouchedOpeningSnapshot {
            if entry.hasDeferredExternalChange || entry.deferredOpeningWritableNotice {
                startExternalRead(entry)
            }
        } else if entry.hasDeferredExternalChange, !entry.fenced {
            entry.awaitsOpeningVerification = true
            startExternalRead(entry)
        }
    }
}

extension IOSDocumentFailure {
    /// The read found no file: a deletion or move, even before the file presenter reports it.
    /// The snapshot can then be the only copy, so it never counts as untouched.
    var provesMissingFile: Bool {
        self == .access(.notFound)
    }
}
