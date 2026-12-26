import MarkdownCore
import SwiftUI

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
            MalformedFrontmatterRows(
                title: isTOML ? "TOML frontmatter" : "Invalid YAML",
                systemImage: isTOML ? "lock.fill" : "exclamationmark.triangle.fill",
                rawYAML: block.rawYAML,
                message: error.message
            )
        } else if let block = result.block {
            if block.fields.isEmpty {
                Text("The frontmatter block is empty.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(block.fields) { field in
                    FrontmatterFieldRow(field: field, update: updateField(key:value:))
                }
            }
        } else {
            HStack {
                Text("No frontmatter")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Add", action: insertDefaultBlock)
            }
        }
    }

    private func updateField(key: String, value: FrontmatterValue) {
        guard let updatedText = Frontmatter.updating(currentText(), key: key, value: value) else {
            return
        }
        replaceText(updatedText)
    }

    private func insertDefaultBlock() {
        replaceText(
            Frontmatter.insertingDefaultBlock(
                into: currentText(),
                date: FrontmatterDateFormatting.string(from: Date())
            )
        )
    }
}

private struct FrontmatterFieldRow: View {
    let field: FrontmatterField
    let update: (String, FrontmatterValue) -> Void

    var body: some View {
        switch field.value {
        case let .bool(value):
            InspectorRow(field.key) {
                Toggle(field.key, isOn: Binding(
                    get: { value },
                    set: { update(field.key, .bool($0)) }
                ))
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
                StringFieldRow(key: field.key, value: value) { update(field.key, .date($0)) }
            }
        case let .stringList(values):
            TagsRow(key: field.key, values: values) { update(field.key, .stringList($0)) }
        case let .string(value):
            StringFieldRow(key: field.key, value: value) { update(field.key, .string($0)) }
        case let .raw(value):
            InspectorRow(field.key) {
                RawYAMLText(text: value, lineLimit: 6)
                    .help("This value can only be edited in the source.")
            }
        }
    }
}

private struct StringFieldRow: View {
    let key: String
    let value: String
    let update: (String) -> Void

    var body: some View {
        InspectorRow(key) {
            TextField(key, text: Binding(get: { value }, set: { update($0) }), axis: .vertical)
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
                        if let draft, Self.splitTags(draft) != newValues {
                            self.draft = nil
                        }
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
                if tags != values {
                    update(tags)
                }
            }
        )
    }

    private static func splitTags(_ value: String) -> [String] {
        value
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

private struct MalformedFrontmatterRows: View {
    let title: String
    let systemImage: String
    let rawYAML: String
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(title)
                    .fontWeight(.semibold)
            } icon: {
                Image(systemName: systemImage)
                    .symbolRenderingMode(.multicolor)
            }

            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            RawYAMLText(text: rawYAML, lineLimit: 12)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Read-only YAML shown as selectable monospaced text; the source stays the only editor.
private struct RawYAMLText: View {
    let text: String
    let lineLimit: Int

    var body: some View {
        Text(text)
            .font(.system(.caption, design: .monospaced))
            .lineLimit(lineLimit)
            .textSelection(.enabled)
            .padding(6)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

enum FrontmatterDateFormatting {
    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var formatters: [String: DateFormatter] = [:]

        func withFormatter<T>(
            dateFormat: String,
            timeZone: TimeZone,
            _ body: (DateFormatter) -> T
        ) -> T {
            let key = "\(dateFormat)\0\(timeZone.identifier)"
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateFormatter
            if let cached = formatters[key] {
                formatter = cached
            } else {
                let created = DateFormatter()
                created.calendar = Calendar(identifier: .gregorian)
                created.isLenient = false
                created.locale = Locale(identifier: "en_US_POSIX")
                created.timeZone = timeZone
                created.dateFormat = dateFormat
                formatters[key] = created
                formatter = created
            }
            return body(formatter)
        }
    }

    private static let cache = Cache()

    static func string(from date: Date, timeZone: TimeZone = .current) -> String {
        cache.withFormatter(dateFormat: "yyyy-MM-dd", timeZone: timeZone) {
            $0.string(from: date)
        }
    }

    /// Noon of the calendar day. Midnight does not exist on the day daylight time starts in
    /// zones that switch at 00:00 (Havana, Santiago, Beirut), so parsing the bare day there
    /// failed and the picker showed today instead.
    static func date(from string: String, timeZone: TimeZone = .current) -> Date? {
        cache.withFormatter(dateFormat: "yyyy-MM-dd HH", timeZone: timeZone) {
            $0.date(from: string + " 12")
        }
    }
}
