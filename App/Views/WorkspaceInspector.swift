import AppKit
import MarkdownCore
import SwiftUI

/// Xcode-style document inspector: frontmatter fields and file details in plain headed
/// sections, hosted by `InspectorColumn`.
struct WorkspaceInspector: View {
    @EnvironmentObject private var appState: AppState

    /// Folder path relative to the workspace root when inside it, else the full folder path.
    /// Uses `JumpBarMenus.relativePath` so a symlinked root resolves the same way.
    @MainActor
    static func location(of fileURL: URL, rootURL: URL?) -> String {
        let folder = fileURL.deletingLastPathComponent().standardizedFileURL
        guard let relativePath = JumpBarMenus.relativePath(of: folder, under: rootURL) else {
            return folder.path(percentEncoded: false)
        }
        let segments = [rootURL?.lastPathComponent ?? ""] + relativePath.split(separator: "/").map(String.init)
        return segments.joined(separator: " › ")
    }

    var body: some View {
        DocumentInspectorForm(session: appState.shownSession, rootURL: appState.workspaceRootURL) { newText, session in
            appState.replaceDocumentText(newText, in: session)
        }
        .id(ObjectIdentifier(appState.shownSession))
    }
}

private struct DocumentInspectorForm: View {
    @ObservedObject var session: DocumentSession
    let rootURL: URL?
    let replaceText: (String, DocumentSession) -> Void
    /// Parsed frontmatter shown by the rows. Assigned only when the parse result changes.
    @State private var frontmatter = FrontmatterParseResult(block: nil)
    /// Not observed: holds the last parsed frontmatter prefix so body-only edits skip Yams.
    @State private var frontmatterMemo = FrontmatterParseMemo()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                InspectorSection("Frontmatter") {
                    FrontmatterRows(
                        result: frontmatter,
                        currentText: { session.text },
                        replaceText: { newText in
                            replaceText(newText, session)
                            refreshFrontmatter(from: session.text)
                        }
                    )
                }

                Divider().padding(.horizontal, 12)

                InspectorSection("File") {
                    InspectorRow("Name") {
                        Text(session.fileURL?.lastPathComponent ?? "Untitled").lineLimit(2).truncationMode(.middle)
                    }
                    InspectorRow("Type") { Text(session.fileKind.displayName) }
                    if let fileURL = session.fileURL {
                        InspectorRow("Location") {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(WorkspaceInspector.location(of: fileURL, rootURL: rootURL))
                                    .lineLimit(3)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                                } label: {
                                    Image(systemName: "arrow.forward.circle.fill").symbolRenderingMode(.hierarchical)
                                }
                                .buttonStyle(.borderless)
                                .help("Show in Finder")
                                .accessibilityLabel("Show in Finder")
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .controlSize(.small)
        .task(id: ObjectIdentifier(session)) { await observeSession() }
    }

    private func refreshFrontmatter(from text: String) {
        if frontmatterMemo.update(text: text) { frontmatter = frontmatterMemo.result }
    }

    /// Follows the session's text with a debounce: typing in the editor must not re-render
    /// the inspector (or re-parse its frontmatter) on every keystroke.
    @MainActor
    private func observeSession() async {
        refreshFrontmatter(from: session.text)
        var debounce: Task<Void, Never>?
        defer { debounce?.cancel() }
        for await change in session.textChanges(includeCurrent: false) {
            debounce?.cancel()
            let text = change.text
            debounce = Task { @MainActor in
                try? await Task.sleep(for: InspectorTiming.textDebounce)
                guard !Task.isCancelled else { return }
                refreshFrontmatter(from: text)
            }
        }
    }
}

enum InspectorTiming {
    static let textDebounce: Duration = .milliseconds(150)
}

/// An inspector section like Xcode's: a bold title over a two-column label/value grid.
/// Children that are not `InspectorRow`s span both columns.
struct InspectorSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 9) { content }
        }
        .font(.subheadline)
        .padding(12)
    }
}

/// One inspector row: a trailing-aligned secondary label, then the value or control.
struct InspectorRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 88, alignment: .trailing)
                .gridColumnAlignment(.trailing)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Frontmatter rows for the inspector's Frontmatter section; the source text stays the only
/// model.
///
/// The inspector owns text observation and parsing (one debounced, memoized `.task` for the
/// whole inspector). These rows show `result` and hand every edit back as a complete
/// replacement document derived from the session's text at the moment of the edit. They are
/// `InspectorSection` grid children: `InspectorRow`s, or full-width status views.
struct FrontmatterRows: View {
    let result: FrontmatterParseResult
    let currentText: () -> String
    let replaceText: (String) -> Void

    var body: some View {
        if let error = result.error, let block = result.block {
            let isTOML = block.format == .toml
            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text(isTOML ? "TOML frontmatter" : "Invalid YAML").fontWeight(.semibold)
                } icon: {
                    Image(systemName: isTOML ? "lock.fill" : "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
                Text(error.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                rawYAML(block.rawYAML, lineLimit: 12).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if let block = result.block {
            if block.fields.isEmpty {
                Text("The frontmatter block is empty.").foregroundStyle(.secondary)
            } else {
                ForEach(block.fields) { field in
                    FrontmatterFieldRow(field: field, update: updateField)
                }
            }
        } else {
            HStack {
                Text("No frontmatter").foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Add") {
                    replaceText(Frontmatter.insertingDefaultBlock(
                        into: currentText(),
                        date: FrontmatterDateFormatting.string(from: Date())
                    ))
                }
            }
        }
    }

    private func updateField(key: String, value: FrontmatterValue) {
        guard let updated = Frontmatter.updating(currentText(), key: key, value: value) else { return }
        replaceText(updated)
    }

    private func rawYAML(_ text: String, lineLimit: Int) -> some View {
        Text(text)
            .font(.system(.caption, design: .monospaced))
            .lineLimit(lineLimit)
            .textSelection(.enabled)
            .padding(6)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

private struct FrontmatterFieldRow: View {
    let field: FrontmatterField
    let update: (String, FrontmatterValue) -> Void

    var body: some View {
        switch field.value {
        case let .bool(value):
            InspectorRow(field.key) {
                Toggle(field.key, isOn: Binding(get: { value }, set: { update(field.key, .bool($0)) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
        case let .date(value):
            if Frontmatter.isPlainCalendarDate(value) {
                InspectorRow(field.key) {
                    DatePicker(
                        field.key,
                        selection: Binding(
                            get: { FrontmatterDateFormatting.date(from: value) ?? Date() },
                            set: { update(field.key, .date(FrontmatterDateFormatting.string(from: $0))) }
                        ),
                        displayedComponents: .date
                    )
                    .labelsHidden()
                    .datePickerStyle(.stepperField)
                }
            } else {
                stringRow(value) { update(field.key, .date($0)) }
            }
        case let .stringList(values):
            TagsRow(key: field.key, values: values) { update(field.key, .stringList($0)) }
        case let .string(value):
            stringRow(value) { update(field.key, .string($0)) }
        case let .raw(value):
            InspectorRow(field.key) {
                Text(value)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(6)
                    .textSelection(.enabled)
                    .padding(6)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .help("This value can only be edited in the source.")
            }
        }
    }

    private func stringRow(_ value: String, onUpdate: @escaping (String) -> Void) -> some View {
        InspectorRow(field.key) {
            TextField(field.key, text: Binding(get: { value }, set: onUpdate), axis: .vertical)
                .labelsHidden()
                .lineLimit(1 ... 4)
                .textFieldStyle(.roundedBorder)
        }
    }
}

private struct TagsRow: View {
    let key: String
    let values: [String]
    let update: ([String]) -> Void
    /// What the user is typing. Rebuilding the field from `values` on every key would
    /// drop a trailing comma or space before the next tag can be typed.
    @State private var draft: String?

    var body: some View {
        InspectorRow(key) {
            VStack(alignment: .leading, spacing: 6) {
                TextField(key, text: tagsBinding, prompt: Text("Comma-separated"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { draft = nil }
                    .onChange(of: values) { _, newValues in
                        if let draft, Self.splitTags(draft) != newValues { self.draft = nil }
                    }
                if !values.isEmpty {
                    TagFlowLayout {
                        ForEach(Array(values.enumerated()), id: \.offset) { _, tag in
                            Text(tag)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.tint)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(.tint.opacity(0.14), in: Capsule())
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Tags: \(values.joined(separator: ", "))")
                }
            }
        }
    }

    private var tagsBinding: Binding<String> {
        Binding(
            get: { draft ?? values.joined(separator: ", ") },
            set: {
                draft = $0
                let tags = Self.splitTags($0)
                if tags != values { update(tags) }
            }
        )
    }

    private static func splitTags(_ value: String) -> [String] {
        value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

enum FrontmatterDateFormatting {
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var formatters: [String: DateFormatter] = [:]

        func withFormatter<Value>(dateFormat: String, timeZone: TimeZone, _ body: (DateFormatter) -> Value) -> Value {
            let key = "\(dateFormat)\0\(timeZone.identifier)"
            lock.lock()
            defer { lock.unlock() }
            let formatter = formatters[key] ?? {
                let created = DateFormatter()
                created.calendar = Calendar(identifier: .gregorian)
                created.isLenient = false
                created.locale = Locale(identifier: "en_US_POSIX")
                created.timeZone = timeZone
                created.dateFormat = dateFormat
                formatters[key] = created
                return created
            }()
            return body(formatter)
        }
    }

    private static let cache = Cache()

    static func string(from date: Date, timeZone: TimeZone = .current) -> String {
        cache.withFormatter(dateFormat: "yyyy-MM-dd", timeZone: timeZone) { $0.string(from: date) }
    }

    /// Noon of the calendar day. Midnight does not exist on the day daylight time starts in
    /// zones that switch at 00:00 (Havana, Santiago, Beirut), so parsing the bare day there
    /// failed and the picker showed today instead.
    static func date(from string: String, timeZone: TimeZone = .current) -> Date? {
        cache.withFormatter(dateFormat: "yyyy-MM-dd HH", timeZone: timeZone) { $0.date(from: string + " 12") }
    }
}

/// Reuses the inspector's frontmatter parse while only the document body changes.
@MainActor
final class FrontmatterParseMemo {
    private var prefix: String?
    private(set) var result = FrontmatterParseResult(block: nil)
    /// Number of `Frontmatter.parse` calls made (tests).
    private(set) var parseCount = 0

    /// Returns `true` when the result changed.
    @discardableResult
    func update(text: String) -> Bool {
        let determiningPrefix = Frontmatter.determiningPrefix(of: text)
        if let prefix, ExactSourceText.matches(prefix, determiningPrefix) { return false }
        prefix = determiningPrefix
        parseCount += 1
        let newResult = Frontmatter.parse(determiningPrefix)
        guard newResult != result || !ExactSourceText.matches(
            newResult.block?.rawYAML ?? "", result.block?.rawYAML ?? ""
        ) else { return false }
        result = newResult
        return true
    }
}
