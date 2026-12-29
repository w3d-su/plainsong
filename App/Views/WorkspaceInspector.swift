import AppKit
import Combine
import MarkdownCore
import SwiftUI

struct InspectorColumn: View {
    @Binding var width: Double
    var availableWidth: CGFloat, contentMinimum: CGFloat
    @State private var widthAtDragStart: Double?
    @State private var isShowingResizeCursor = false

    var body: some View {
        let minW = InspectorLayout.widthRange.lowerBound
        let maxW = InspectorLayout.upperBound(availableWidth: availableWidth, contentMinimum: contentMinimum)
        let clamped = Int(min(max(width, minW), maxW)), maxI = Int(maxW)
        let axView = NSViewBox(make: InspectorAXView.init, update: { vw in
            vw.onStep = { width = min(max(width + $0, minW), maxW) }
            vw.setAccessibilityElement(true); vw.setAccessibilityRole(.slider)
            vw.setAccessibilityLabel("Inspector width"); vw.setAccessibilityValue(NSNumber(value: clamped))
            vw.setAccessibilityValueDescription("\(clamped) points")
            vw.setAccessibilityMaxValue(NSNumber(value: maxI)); vw.setAccessibilityMinValue(NSNumber(value: Int(minW)))
        })
        HStack(spacing: 0) {
            Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1).padding(.horizontal, 2)
                .contentShape(Rectangle()).onHover { inside in
                    guard inside != isShowingResizeCursor else { return }; isShowingResizeCursor = inside
                    if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                }.gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { val in
                    let start = widthAtDragStart ?? InspectorLayout.clamped(width); widthAtDragStart = start
                    width = min(max(start - val.translation.width, minW), maxW)
                }.onEnded { _ in widthAtDragStart = nil })
                .onDisappear { if isShowingResizeCursor { isShowingResizeCursor = false; NSCursor.pop() } }
                .workspaceFrameProbe("handle").background(axView)
            WorkspaceInspector().frame(width: InspectorLayout.clamped(width)).frame(maxHeight: .infinity)
                .workspaceFrameProbe("inspector")
        }
    }
}

private final class InspectorAXView: NSView {
    var onStep: ((Double) -> Void)?
    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func accessibilityPerformIncrement() -> Bool {
        onStep?(10); return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        onStep?(-10); return true
    }
}

enum InspectorLayout {
    static let widthRange = 240.0 ... 360.0, defaultWidth = 280.0, handleWidth = 5.0
    static func clamped(_ width: Double) -> Double {
        min(max(width, widthRange.lowerBound), widthRange.upperBound)
    }

    static func upperBound(availableWidth: CGFloat, contentMinimum: CGFloat) -> Double {
        min(widthRange.upperBound, max(availableWidth - contentMinimum - handleWidth, widthRange.lowerBound))
    }

    static func clamped(_ width: Double, availableWidth: CGFloat, contentMinimum: CGFloat) -> Double {
        let hi = upperBound(availableWidth: availableWidth, contentMinimum: contentMinimum)
        return min(max(width, widthRange.lowerBound), hi)
    }

    static func grownWindowFrame(_ frame: NSRect, deficit: CGFloat, visible: NSRect) -> NSRect {
        var grown = frame; grown.size.width = max(frame.width, min(frame.width + deficit, visible.width))
        guard grown.width > frame.width else { return frame }
        grown.origin.x = min(max(grown.origin.x, visible.minX), visible.maxX - grown.width); return grown
    }
}

@MainActor final class InspectorVisibility: ObservableObject {
    @Published private(set) var userIntent: Bool
    @Published private(set) var isPresented = false
    @Published private(set) var hasDocument = false
    private weak var window: NSWindow?
    private nonisolated(unsafe) var keyTokens: [NSObjectProtocol] = []
    private var availableWidth: CGFloat = 0, requiredWidth: CGFloat = 0, recordedHasDocument = false

    init(userIntent: Bool) {
        self.userIntent = userIntent
    }

    deinit { keyTokens.forEach(NotificationCenter.default.removeObserver) }

    func recordLayout(availableWidth: CGFloat, inspectorWidth: Double, contentMinimum: CGFloat, hasDocument: Bool) {
        self.availableWidth = availableWidth; recordedHasDocument = hasDocument
        requiredWidth = contentMinimum + InspectorLayout.clamped(inspectorWidth) + InspectorLayout.handleWidth
    }

    func applyRecordedLayout() {
        if hasDocument != recordedHasDocument { hasDocument = recordedHasDocument }; refreshVisibility()
    }

    func updateLayout(availableWidth: CGFloat, inspectorWidth: Double, contentMinimum: CGFloat, hasDocument: Bool) {
        recordLayout(availableWidth: availableWidth, inspectorWidth: inspectorWidth,
                     contentMinimum: contentMinimum, hasDocument: hasDocument); applyRecordedLayout()
    }

    func setUserIntent(_ intent: Bool) {
        if userIntent != intent { userIntent = intent }; refreshVisibility()
    }

    func toggle() {
        guard recordedHasDocument else { return }; let show = !isPresented; setUserIntent(show)
        guard show, requiredWidth > availableWidth, let window, !window.styleMask.contains(.fullScreen),
              let screen = window.screen else { return }
        let grown = InspectorLayout.grownWindowFrame(
            window.frame, deficit: requiredWidth - availableWidth, visible: screen.visibleFrame
        )
        if grown.width > window.frame.width { window.setFrame(grown, display: true) }
    }

    private func refreshVisibility() {
        let vis = userIntent && recordedHasDocument && availableWidth >= requiredWidth
        if isPresented != vis { isPresented = vis }
    }

    func attach(to window: NSWindow) {
        guard self.window !== window else { return }; self.window = window
        keyTokens.forEach(NotificationCenter.default.removeObserver)
        let pairs: [(Notification.Name, Bool)] = [
            (NSWindow.didBecomeKeyNotification, true), (NSWindow.willCloseNotification, false),
            (NSWindow.didResignKeyNotification, false),
        ]
        keyTokens = pairs.map { name, isKey in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }; let menu = InspectorMenuState.shared
                    if isKey { menu.windowBecameKey(self) } else { menu.windowResignedKey(self) }
                }
            }
        }
        if window.isKeyWindow { InspectorMenuState.shared.windowBecameKey(self) }
    }
}

@MainActor final class InspectorMenuState: ObservableObject {
    static let shared = InspectorMenuState()
    @Published private(set) var isKeyWindowInspectorPresented: Bool?
    private weak var keyWindowVisibility: InspectorVisibility?
    private var sub: AnyCancellable?

    func windowBecameKey(_ visibility: InspectorVisibility) {
        keyWindowVisibility = visibility; sub = visibility.$isPresented.combineLatest(visibility.$hasDocument)
            .sink { [weak self] presented, hasDoc in self?.isKeyWindowInspectorPresented = hasDoc ? presented : nil }
    }

    func windowResignedKey(_ visibility: InspectorVisibility) {
        guard keyWindowVisibility === visibility else { return }
        keyWindowVisibility = nil; sub = nil; isKeyWindowInspectorPresented = nil
    }

    func toggleKeyWindowInspector() {
        keyWindowVisibility?.toggle()
    }
}

struct WorkspaceInspector: View {
    @EnvironmentObject private var appState: AppState

    @MainActor static func location(of fileURL: URL, rootURL: URL?) -> String {
        let folder = fileURL.deletingLastPathComponent().standardizedFileURL
        guard let rel = JumpBarMenus.relativePath(of: folder, under: rootURL) else {
            return folder.path(percentEncoded: false)
        }
        return ([rootURL?.lastPathComponent ?? ""] + rel.split(separator: "/").map(String.init))
            .joined(separator: " › ")
    }

    var body: some View {
        DocumentInspectorForm(session: appState.shownSession, rootURL: appState.workspaceRootURL) {
            appState.replaceDocumentText($0, in: $1)
        }.id(ObjectIdentifier(appState.shownSession))
    }
}

private func inspectorRow(_ label: String, @ViewBuilder content: () -> some View) -> some View {
    GridRow {
        Text(label).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: 88, alignment: .trailing).gridColumnAlignment(.trailing)
        content().frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func monoCodeBox(_ text: String, lineLimit: Int) -> some View {
    Text(text).font(.system(.caption, design: .monospaced)).lineLimit(lineLimit).textSelection(.enabled)
        .padding(6).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
}

private struct DocumentInspectorForm: View {
    @ObservedObject var session: DocumentSession
    let rootURL: URL?, replaceText: (String, DocumentSession) -> Void
    @State private var frontmatter = FrontmatterParseResult(block: nil)
    @State private var frontmatterMemo = FrontmatterParseMemo()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                section("Frontmatter") {
                    if let error = frontmatter.error, let block = frontmatter.block {
                        let isTOML = block.format == .toml, ic = isTOML ? "lock.fill" : "exclamationmark.triangle.fill"
                        VStack(alignment: .leading, spacing: 6) {
                            Label { Text(isTOML ? "TOML frontmatter" : "Invalid YAML").fontWeight(.semibold) } icon: {
                                Image(systemName: ic).symbolRenderingMode(.multicolor)
                            }
                            Text(error.message).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            monoCodeBox(block.rawYAML, lineLimit: 12).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if let block = frontmatter.block {
                        if block.fields.isEmpty {
                            Text("The frontmatter block is empty.").foregroundStyle(.secondary)
                        } else { ForEach(block.fields) { fieldRow($0) } }
                    } else {
                        HStack {
                            Text("No frontmatter").foregroundStyle(.secondary); Spacer(minLength: 8)
                            Button("Add") {
                                let dt = FrontmatterDateFormatting.string(from: Date())
                                replaceText(Frontmatter.insertingDefaultBlock(into: session.text, date: dt), session)
                                if frontmatterMemo.update(text: session.text) { frontmatter = frontmatterMemo.result }
                            }
                        }
                    }
                }
                Divider().padding(.horizontal, 12)
                section("File") {
                    inspectorRow("Name") {
                        Text(session.fileURL?.lastPathComponent ?? "Untitled").lineLimit(2).truncationMode(.middle)
                    }
                    inspectorRow("Type") { Text(session.fileKind.displayName) }
                    if let fileURL = session.fileURL {
                        inspectorRow("Location") {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(WorkspaceInspector.location(of: fileURL, rootURL: rootURL))
                                    .lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                                Button { revealInFinder(fileURL) } label: {
                                    Image(systemName: "arrow.forward.circle.fill").symbolRenderingMode(.hierarchical)
                                }.buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show in Finder")
                            }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.controlSize(.small).task(id: ObjectIdentifier(session)) {
            if frontmatterMemo.update(text: session.text) { frontmatter = frontmatterMemo.result }
            var debounce: Task<Void, Never>?; defer { debounce?.cancel() }
            for await change in session.textChanges(includeCurrent: false) {
                debounce?.cancel(); let text = change.text
                debounce = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    if !Task.isCancelled, frontmatterMemo.update(text: text) { frontmatter = frontmatterMemo.result }
                }
            }
        }
    }

    private func section(_ title: String, @ViewBuilder _ body: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 9) { body() }
        }.font(.subheadline).padding(12)
    }

    @ViewBuilder private func fieldRow(_ field: FrontmatterField) -> some View {
        switch field.value {
        case let .bool(val):
            let on = Binding(get: { val }, set: { updateField(field.key, .bool($0)) })
            inspectorRow(field.key) {
                Toggle(field.key, isOn: on).labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
        case let .date(val):
            if Frontmatter.isPlainCalendarDate(val) {
                let sel = Binding(get: { FrontmatterDateFormatting.date(from: val) ?? Date() },
                                  set: { updateField(field.key, .date(FrontmatterDateFormatting.string(from: $0))) })
                inspectorRow(field.key) {
                    DatePicker(field.key, selection: sel, displayedComponents: .date)
                        .labelsHidden().datePickerStyle(.stepperField)
                }
            } else { stringRow(field.key, val) { updateField(field.key, .date($0)) } }
        case let .stringList(vals): TagsRow(key: field.key, values: vals) { updateField(field.key, .stringList($0)) }
        case let .string(val): stringRow(field.key, val) { updateField(field.key, .string($0)) }
        case let .raw(val):
            inspectorRow(field.key) {
                monoCodeBox(val, lineLimit: 6).help("This value can only be edited in the source.")
            }
        }
    }

    private func stringRow(_ key: String, _ val: String, onUpdate: @escaping (String) -> Void) -> some View {
        let bind = Binding(get: { val }, set: onUpdate)
        return inspectorRow(key) {
            TextField(key, text: bind, axis: .vertical).labelsHidden().lineLimit(1 ... 4).textFieldStyle(.roundedBorder)
        }
    }

    private func updateField(_ key: String, _ value: FrontmatterValue) {
        if let updated = Frontmatter.updating(session.text, key: key, value: value) {
            replaceText(updated, session)
            if frontmatterMemo.update(text: session.text) { frontmatter = frontmatterMemo.result }
        }
    }
}

private struct TagsRow: View {
    let key: String, values: [String], update: ([String]) -> Void
    @State private var draft: String?

    var body: some View {
        let split: (String) -> [String] = {
            $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let bind = Binding(get: { draft ?? values.joined(separator: ", ") }, set: {
            draft = $0; let tags = split($0); if tags != values { update(tags) }
        })
        inspectorRow(key) {
            VStack(alignment: .leading, spacing: 6) {
                TextField(key, text: bind, prompt: Text("Comma-separated")).labelsHidden()
                    .textFieldStyle(.roundedBorder).onSubmit { draft = nil }
                    .onChange(of: values) { _, new in if let draft, split(draft) != new { self.draft = nil } }
                if !values.isEmpty {
                    TagFlowLayout {
                        ForEach(Array(values.enumerated()), id: \.offset) { _, tag in
                            Text(tag).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.tint)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(.tint.opacity(0.14), in: Capsule())
                        }
                    }.accessibilityElement(children: .combine)
                        .accessibilityLabel("Tags: \(values.joined(separator: ", "))")
                }
            }
        }
    }
}

enum FrontmatterDateFormatting {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var map: [String: DateFormatter] = [:]

    private static func with<V>(_ fmt: String, _ tz: TimeZone, _ body: (DateFormatter) -> V) -> V {
        lock.withLock {
            let key = "\(fmt)\0\(tz.identifier)"
            let df = map[key] ?? {
                let fm = DateFormatter(); fm.calendar = Calendar(identifier: .gregorian); fm.isLenient = false
                fm.locale = Locale(identifier: "en_US_POSIX"); fm.timeZone = tz; fm.dateFormat = fmt
                map[key] = fm; return fm
            }()
            return body(df)
        }
    }

    static func string(from date: Date, timeZone: TimeZone = .current) -> String {
        with("yyyy-MM-dd", timeZone) { $0.string(from: date) }
    }

    static func date(from string: String, timeZone: TimeZone = .current) -> Date? {
        with("yyyy-MM-dd HH", timeZone) { $0.date(from: string + " 12") }
    }
}

@MainActor final class FrontmatterParseMemo {
    private var prefix: String?
    private(set) var result = FrontmatterParseResult(block: nil), parseCount = 0

    @discardableResult func update(text: String) -> Bool {
        let next = Frontmatter.determiningPrefix(of: text)
        if let prefix, ExactSourceText.matches(prefix, next) { return false }
        prefix = next; parseCount += 1; let parsed = Frontmatter.parse(next)
        guard parsed != result || !ExactSourceText.matches(parsed.block?.rawYAML ?? "", result.block?.rawYAML ?? "")
        else { return false }
        result = parsed; return true
    }
}
