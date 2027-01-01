import CoreFoundation
import Foundation
import MarkdownCore

private struct BridgeFields {
    let dict: [String: Any]

    func int(_ key: String) -> Int? {
        guard let num = dict[key] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
              let val = Int(exactly: num.doubleValue)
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
    /// The JavaScript-to-Swift messages other than `exportHTMLResult` (which has its own
    /// reader), accepting exactly what the Codable decoder accepts from the same body:
    /// integers must be non-Boolean whole numbers, Booleans must be Booleans, extra keys
    /// are ignored. Swift-to-JavaScript names are not inbound and read as nil.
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
