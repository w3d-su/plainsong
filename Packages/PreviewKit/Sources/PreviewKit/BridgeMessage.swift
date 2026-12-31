import CoreFoundation
import Foundation
import MarkdownCore

public enum PreviewBridge {
    public static let protocolVersion = 10
}

public enum BridgeMessageName: String, CaseIterable, Codable, Sendable {
    case ready
    case render
    case renderComplete
    case scrollToLine
    case previewScrolled
    case linkClicked
    case checkboxToggled
    case setTheme
    case exportHTML
    case exportHTMLResult
}

public enum PreviewFileKind: String, Codable, Sendable {
    case md, mdx
    public init(_ fileKind: FileKind) {
        self = fileKind == .mdx ? .mdx : .md
    }
}

public enum PreviewLineBreaks: String, CaseIterable, Codable, Sendable { case standard, preserve }

public struct ReadyPayload: Codable, Equatable, Sendable {
    public let protocolVersion: Int
    public init(protocolVersion: Int) {
        self.protocolVersion = protocolVersion
    }
}

public struct RenderPayload: Codable, Equatable, Sendable {
    public let renderID: Int
    public let version: Int
    public let fileKind: PreviewFileKind
    public let text: String
    public let baseDir: String?
    public let assetRootID: String
    public let theme: String
    public let allowRemoteImages: Bool
    public let lineBreaks: PreviewLineBreaks

    public init(
        renderID: Int, version: Int, fileKind: PreviewFileKind, text: String,
        baseDir: String?, theme: String, allowRemoteImages: Bool,
        assetRootID: String = "", lineBreaks: PreviewLineBreaks = .standard
    ) {
        self.renderID = renderID; self.version = version; self.fileKind = fileKind
        self.text = text; self.baseDir = baseDir; self.assetRootID = assetRootID
        self.theme = theme; self.allowRemoteImages = allowRemoteImages; self.lineBreaks = lineBreaks
    }

    public init(
        change: DocumentTextChange, renderID: Int, theme: String, allowRemoteImages: Bool,
        baseDir: String? = nil, assetRootID: String = "", lineBreaks: PreviewLineBreaks = .standard
    ) {
        self.init(
            renderID: renderID, version: change.version, fileKind: PreviewFileKind(change.fileKind),
            text: change.text, baseDir: baseDir, theme: theme,
            allowRemoteImages: allowRemoteImages, assetRootID: assetRootID, lineBreaks: lineBreaks
        )
    }
}

public struct RenderCompletePayload: Codable, Equatable, Sendable {
    public let renderID: Int
    public let version: Int
    public let blockCount: Int
    public init(renderID: Int, version: Int, blockCount: Int) {
        self.renderID = renderID; self.version = version; self.blockCount = blockCount
    }
}

public struct ScrollToLinePayload: Codable, Equatable, Sendable {
    public let line: Int
    public let animated: Bool
    public init(line: Int, animated: Bool) {
        self.line = line; self.animated = animated
    }
}

public struct PreviewScrolledPayload: Codable, Equatable, Sendable {
    public let topVisibleLine: Int
    public init(topVisibleLine: Int) {
        self.topVisibleLine = topVisibleLine
    }
}

public struct LinkClickedPayload: Codable, Equatable, Sendable {
    public let href: String
    public init(href: String) {
        self.href = href
    }
}

public struct CheckboxToggledPayload: Codable, Equatable, Sendable {
    public let renderID: Int
    public let line: Int
    public let checked: Bool
    public let version: Int
    public init(renderID: Int, line: Int, checked: Bool, version: Int) {
        self.renderID = renderID; self.line = line; self.checked = checked; self.version = version
    }
}

public struct SetThemePayload: Codable, Equatable, Sendable {
    public let theme: String
    public let allowRemoteImages: Bool
    public init(theme: String, allowRemoteImages: Bool) {
        self.theme = theme; self.allowRemoteImages = allowRemoteImages
    }
}

public enum ExportHTMLPhase: String, Codable, Equatable, Sendable { case discovery, finalization }
public enum ExportResourceKind: String, Codable, Equatable, Sendable { case image, font }
public enum ExportResourceAction: String, Codable, Equatable, Sendable { case embed, omit }

public struct ExportResourceDescriptor: Codable, Equatable, Sendable {
    public let resourceID: String
    public let kind: ExportResourceKind
    public let src: String
    public init(resourceID: String, kind: ExportResourceKind, src: String) {
        self.resourceID = resourceID; self.kind = kind; self.src = src
    }
}

public struct ExportResourceOutcome: Codable, Equatable, Sendable {
    public let resourceID: String
    public let kind: ExportResourceKind
    public let action: ExportResourceAction
    public let dataURI: String?
    public let dataURIFrom: String?
    public let reason: String?

    public init(
        resourceID: String, kind: ExportResourceKind, action: ExportResourceAction,
        dataURI: String? = nil, dataURIFrom: String? = nil, reason: String? = nil
    ) {
        self.resourceID = resourceID; self.kind = kind; self.action = action
        self.dataURI = dataURI; self.dataURIFrom = dataURIFrom; self.reason = reason
    }

    public static func omit(
        _ resource: ExportResourceDescriptor,
        reason: String = "unresolved-in-static-skeleton"
    ) -> ExportResourceOutcome {
        ExportResourceOutcome(resourceID: resource.resourceID, kind: resource.kind, action: .omit, reason: reason)
    }
}

public struct ExportHTMLPayload: Codable, Equatable, Sendable {
    public let exportID: Int
    public let renderID: Int
    public let documentTitle: String?
    public let phase: ExportHTMLPhase
    public let resourceOutcomes: [ExportResourceOutcome]

    public init(
        exportID: Int, renderID: Int, phase: ExportHTMLPhase,
        documentTitle: String? = nil, resourceOutcomes: [ExportResourceOutcome] = []
    ) {
        self.exportID = exportID; self.renderID = renderID; self.documentTitle = documentTitle
        self.phase = phase; self.resourceOutcomes = resourceOutcomes
    }
}

public enum ExportHTMLResultState: Equatable, Sendable {
    case resourcesNeeded(resources: [ExportResourceDescriptor])
    case ready(html: String)
    case failed(reason: String)
}

public struct ExportHTMLResultPayload: Codable, Equatable, Sendable {
    public let exportID: Int
    public let renderID: Int
    public let state: ExportHTMLResultState
    public init(exportID: Int, renderID: Int, state: ExportHTMLResultState) {
        self.exportID = exportID; self.renderID = renderID; self.state = state
    }
}

public enum PreviewHTMLExportResult: Equatable, Sendable {
    case ready(html: String, exportID: Int, renderID: Int)
    case failed(reason: String, exportID: Int, renderID: Int)
}

extension ExportHTMLResultState: Codable {
    private enum CodingKeys: String, CodingKey { case kind, resources, html, reason }
    private enum Kind: String, Codable { case resourcesNeeded, ready, failed }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        switch try box.decode(Kind.self, forKey: .kind) {
        case .resourcesNeeded:
            self = try .resourcesNeeded(resources: box.decode([ExportResourceDescriptor].self, forKey: .resources))
        case .ready:
            self = try .ready(html: box.decode(String.self, forKey: .html))
        case .failed:
            self = try .failed(reason: box.decode(String.self, forKey: .reason))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .resourcesNeeded(resources):
            try box.encode(Kind.resourcesNeeded, forKey: .kind); try box.encode(resources, forKey: .resources)
        case let .ready(html):
            try box.encode(Kind.ready, forKey: .kind); try box.encode(html, forKey: .html)
        case let .failed(reason):
            try box.encode(Kind.failed, forKey: .kind); try box.encode(reason, forKey: .reason)
        }
    }
}

public enum BridgeMessage: Equatable, Sendable {
    case ready(ReadyPayload)
    case render(RenderPayload)
    case renderComplete(RenderCompletePayload)
    case scrollToLine(ScrollToLinePayload)
    case previewScrolled(PreviewScrolledPayload)
    case linkClicked(LinkClickedPayload)
    case checkboxToggled(CheckboxToggledPayload)
    case setTheme(SetThemePayload)
    case exportHTML(ExportHTMLPayload)
    case exportHTMLResult(ExportHTMLResultPayload)

    public var name: BridgeMessageName {
        switch self {
        case .ready: .ready
        case .render: .render
        case .renderComplete: .renderComplete
        case .scrollToLine: .scrollToLine
        case .previewScrolled: .previewScrolled
        case .linkClicked: .linkClicked
        case .checkboxToggled: .checkboxToggled
        case .setTheme: .setTheme
        case .exportHTML: .exportHTML
        case .exportHTMLResult: .exportHTMLResult
        }
    }
}

extension BridgeMessage: Codable {
    private enum CodingKeys: String, CodingKey { case name, payload }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        switch try box.decode(BridgeMessageName.self, forKey: .name) {
        case .ready: self = try .ready(box.decode(ReadyPayload.self, forKey: .payload))
        case .render: self = try .render(box.decode(RenderPayload.self, forKey: .payload))
        case .renderComplete: self = try .renderComplete(box.decode(RenderCompletePayload.self, forKey: .payload))
        case .scrollToLine: self = try .scrollToLine(box.decode(ScrollToLinePayload.self, forKey: .payload))
        case .previewScrolled: self = try .previewScrolled(box.decode(PreviewScrolledPayload.self, forKey: .payload))
        case .linkClicked: self = try .linkClicked(box.decode(LinkClickedPayload.self, forKey: .payload))
        case .checkboxToggled: self = try .checkboxToggled(box.decode(CheckboxToggledPayload.self, forKey: .payload))
        case .setTheme: self = try .setTheme(box.decode(SetThemePayload.self, forKey: .payload))
        case .exportHTML: self = try .exportHTML(box.decode(ExportHTMLPayload.self, forKey: .payload))
        case .exportHTMLResult: self = try .exportHTMLResult(box.decode(ExportHTMLResultPayload.self, forKey: .payload))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: CodingKeys.self)
        try box.encode(name, forKey: .name)
        switch self {
        case let .ready(payload): try box.encode(payload, forKey: .payload)
        case let .render(payload): try box.encode(payload, forKey: .payload)
        case let .renderComplete(payload): try box.encode(payload, forKey: .payload)
        case let .scrollToLine(payload): try box.encode(payload, forKey: .payload)
        case let .previewScrolled(payload): try box.encode(payload, forKey: .payload)
        case let .linkClicked(payload): try box.encode(payload, forKey: .payload)
        case let .checkboxToggled(payload): try box.encode(payload, forKey: .payload)
        case let .setTheme(payload): try box.encode(payload, forKey: .payload)
        case let .exportHTML(payload): try box.encode(payload, forKey: .payload)
        case let .exportHTMLResult(payload): try box.encode(payload, forKey: .payload)
        }
    }
}

// MARK: - Zero-JSON Inbound Decoding & Outbound Transport

private struct BridgeFields {
    let dict: [String: Any]

    func int(_ key: String, nonNegative: Bool = false) -> Int? {
        guard let num = dict[key] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
              let val = Int(exactly: num.doubleValue), !nonNegative || val >= 0
        else { return nil }
        return val
    }

    func bool(_ key: String) -> Bool? {
        guard let num = dict[key] as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else { return nil }
        return num.boolValue
    }

    func renderComplete() -> BridgeMessage? {
        guard let rid = int("renderID"), let ver = int("version"), let cnt = int("blockCount") else { return nil }
        return .renderComplete(RenderCompletePayload(renderID: rid, version: ver, blockCount: cnt))
    }

    func checkboxToggled() -> BridgeMessage? {
        guard let rid = int("renderID"), let line = int("line"),
              let checked = bool("checked"), let ver = int("version") else { return nil }
        return .checkboxToggled(CheckboxToggledPayload(renderID: rid, line: line, checked: checked, version: ver))
    }
}

extension BridgeMessage {
    init?(inboundBridgeBody body: Any) {
        guard let envelope = body as? [String: Any],
              let name = envelope["name"] as? String,
              let payload = envelope["payload"] as? [String: Any]
        else { return nil }
        let fields = BridgeFields(dict: payload)
        let decoded: BridgeMessage? = switch BridgeMessageName(rawValue: name) {
        case .ready: fields.int("protocolVersion").map { .ready(ReadyPayload(protocolVersion: $0)) }
        case .renderComplete: fields.renderComplete()
        case .previewScrolled: fields.int("topVisibleLine").map { .previewScrolled(.init(topVisibleLine: $0)) }
        case .linkClicked: (payload["href"] as? String).map { .linkClicked(LinkClickedPayload(href: $0)) }
        case .checkboxToggled: fields.checkboxToggled()
        case .render, .scrollToLine, .setTheme, .exportHTML, .exportHTMLResult, nil: nil
        }
        guard let decoded else { return nil }
        self = decoded
    }

    var outboundBridgeBody: [String: Any]? {
        switch self {
        case let .render(payload): Self.renderBody(payload)
        case let .scrollToLine(payload):
            ["name": name.rawValue, "payload": ["line": payload.line, "animated": payload.animated]]
        case let .setTheme(payload):
            ["name": name.rawValue, "payload": ["theme": payload.theme, "allowRemoteImages": payload.allowRemoteImages]]
        case let .exportHTML(payload): Self.exportHTMLBody(payload)
        default: nil
        }
    }

    static func renderBody(_ payload: RenderPayload) -> [String: Any] {
        var body: [String: Any] = [
            "renderID": payload.renderID, "version": payload.version, "fileKind": payload.fileKind.rawValue,
            "text": payload.text, "assetRootID": payload.assetRootID, "theme": payload.theme,
            "allowRemoteImages": payload.allowRemoteImages, "lineBreaks": payload.lineBreaks.rawValue,
        ]
        if let baseDir = payload.baseDir { body["baseDir"] = baseDir }
        return ["name": BridgeMessageName.render.rawValue, "payload": body]
    }

    static func exportHTMLBody(_ payload: ExportHTMLPayload) -> [String: Any] {
        let outcomes: [[String: Any]] = payload.resourceOutcomes.map { out in
            var item: [String: Any] = [
                "resourceID": out.resourceID,
                "kind": out.kind.rawValue,
                "action": out.action.rawValue,
            ]
            if let uri = out.dataURI { item["dataURI"] = uri }
            if let from = out.dataURIFrom { item["dataURIFrom"] = from }
            if let reason = out.reason { item["reason"] = reason }
            return item
        }
        var body: [String: Any] = [
            "exportID": payload.exportID, "renderID": payload.renderID,
            "phase": payload.phase.rawValue, "resourceOutcomes": outcomes,
        ]
        if let title = payload.documentTitle { body["documentTitle"] = title }
        return ["name": BridgeMessageName.exportHTML.rawValue, "payload": body]
    }
}
