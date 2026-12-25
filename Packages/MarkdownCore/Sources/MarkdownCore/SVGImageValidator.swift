import Foundation

/// Accept or reject a user SVG before preview serves it as image data.
/// The bytes are never rewritten: callers serve the original data or nothing.
public enum SVGImageAdmission: Equatable, Sendable {
    case admit
    case reject(SVGImageRejection)
}

public enum SVGImageRejection: Equatable, Sendable {
    case tooLarge(byteCount: Int, maximumByteCount: Int)
    case invalidEncoding
    case doctype
    case malformed
    case rootIsNotSVG
    case forbiddenElement(String)
    case eventHandlerAttribute(String)
    case externalReference(String)
    case externalStyle
    case smilHrefTarget
    case processingInstruction(String)
    case tooManyElements(Int)
    case tooDeep(Int)
}

public enum SVGImageValidator {
    public static let maximumByteCount = 1_048_576
    public static let maximumElementCount = 50000
    public static let maximumDepth = 256
    public static let mimeType = "image/svg+xml"
    public static let contentType = "image/svg+xml; charset=utf-8"
    public static let contentSecurityPolicy = "default-src 'none'; style-src 'unsafe-inline'"
    public static let namespace = "http://www.w3.org/2000/svg"

    /// Inert authoring-tool metadata namespaces preserved so Inkscape/Illustrator exports stay valid,
    /// while XHTML, MathML, and all other non-SVG namespaces are rejected on every element.
    static let allowedNamespaces: Set<String> = [
        namespace,
        "http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd",
        "http://www.inkscape.org/namespaces/inkscape",
        "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
        "http://creativecommons.org/ns#",
        "http://purl.org/dc/elements/1.1/",
    ]
    static let forbiddenElements: Set<String> = [
        "embed", "foreignobject", "handler", "iframe", "listener", "object", "script",
    ]
    static let smilElements: Set<String> = [
        "animate", "animatecolor", "animatemotion", "animatetransform", "set",
    ]
    static let alwaysDisallowedURLAttributes: Set<String> = [
        "action", "background", "base", "codebase", "formaction", "ping", "poster", "srcset",
    ]
    static let cssValuedAttributes: Set<String> = [
        "background-image", "border-image", "border-image-source", "clip-path", "content",
        "cursor", "fill", "filter", "list-style-image", "marker", "marker-end", "marker-mid",
        "marker-start", "mask", "mask-image", "shape-outside", "stroke", "style",
    ]
    static let smilValueAttributes: Set<String> = ["by", "from", "to", "values"]
    static let urlEdgeSpaces = CharacterSet(charactersIn: "\u{0}" ... "\u{20}")

    /// Structural check only. `data` is not mutated and is not returned.
    public static func admission(of data: Data) -> SVGImageAdmission {
        guard data.count <= maximumByteCount else {
            return .reject(.tooLarge(byteCount: data.count, maximumByteCount: maximumByteCount))
        }
        guard let source = String(data: data, encoding: .utf8) else { return .reject(.invalidEncoding) }
        if let issue = prologIssue(in: source) { return .reject(issue) }

        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.allowedExternalEntityURLs = []
        let probe = SVGDocumentProbe()
        parser.delegate = probe
        let parsed = parser.parse()
        if let rejection = probe.rejection { return .reject(rejection) }
        return parsed && probe.sawRoot ? .admit : .reject(.malformed)
    }

    static func localName(of key: String) -> String {
        if let brace = key.lastIndex(of: "}") { return String(key[key.index(after: brace)...]) }
        if let colon = key.lastIndex(of: ":") { return String(key[key.index(after: colon)...]) }
        return key
    }

    static func attributeRejection(_ attributes: [String: String], isSMIL: Bool) -> SVGImageRejection? {
        for (key, value) in attributes {
            let name = localName(of: key).lowercased()
            if name.count > 2, name.hasPrefix("on"), name[name.index(name.startIndex, offsetBy: 2)].isLetter {
                return .eventHandlerAttribute(name)
            }
            if alwaysDisallowedURLAttributes.contains(name) { return .externalReference(name) }
            if name == "href" || name == "src", !isFragmentToken(value.trimmingCharacters(in: urlEdgeSpaces)) {
                return .externalReference(name)
            }
            let carriesCSS = cssValuedAttributes.contains(name) || (isSMIL && smilValueAttributes.contains(name))
            if carriesCSS, cssContainsDisallowedReference(value) { return .externalStyle }
        }
        return nil
    }

    static func targetsHref(_ attributes: [String: String]) -> Bool {
        attributes.contains { key, value in
            guard localName(of: key).lowercased() == "attributename" else { return false }
            let target = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return target == "href" || target == "src" || target.hasSuffix(":href")
        }
    }

    static func isFragmentToken(_ value: some StringProtocol) -> Bool {
        let scalars = value.unicodeScalars
        guard scalars.count >= 2, scalars.first == "#" else { return false }
        return scalars.dropFirst().allSatisfy { scalar in
            scalar != "#" && scalar != "(" && scalar != ")" && scalar != "\\" && scalar != "/" && scalar != ":"
                && scalar != "\"" && scalar != "'" && !scalar.properties.isWhitespace
        }
    }

    static func declaredEncoding(in declaration: Substring) -> String? {
        let lowered = declaration.lowercased()
        guard let name = lowered.range(of: "encoding") else { return nil }
        var rest = lowered[name.upperBound...].drop(while: \.isWhitespace)
        guard rest.first == "=" else { return "" }
        rest = rest.dropFirst().drop(while: \.isWhitespace)
        guard let quote = rest.first, quote == "\"" || quote == "'" else { return "" }
        return String(rest.dropFirst().prefix { $0 != quote })
    }

    private static func prologIssue(in source: String) -> SVGImageRejection? {
        var index = source.hasPrefix("\u{FEFF}") ? source.index(after: source.startIndex) : source.startIndex
        var allowsXMLDecl = true
        while index < source.endIndex {
            while index < source.endIndex, source[index].isWhitespace {
                index = source.index(after: index)
            }
            guard index < source.endIndex else { break }
            guard hasPrefix(source, from: index, "<") else { return .malformed }
            if hasPrefix(source, from: index, "<?") {
                switch inspectProcessingInstruction(in: source, at: index, allowsXMLDecl: allowsXMLDecl) {
                case let .advance(next):
                    allowsXMLDecl = false
                    index = next
                    continue
                case let .reject(reason):
                    return reason
                }
            }
            allowsXMLDecl = false
            if hasPrefix(source, from: index, "<!--") {
                guard let end = source.range(of: "-->", range: source.index(index, offsetBy: 4) ..< source.endIndex)?
                    .upperBound else { return .malformed }
                index = end
                continue
            }
            if hasPrefix(source, from: index, "<!doctype") { return .doctype }
            return hasPrefix(source, from: index, "<!") ? .malformed : nil
        }
        return .malformed
    }

    private enum PrologStep {
        case advance(String.Index)
        case reject(SVGImageRejection)
    }

    private static func inspectProcessingInstruction(
        in source: String,
        at index: String.Index,
        allowsXMLDecl: Bool
    ) -> PrologStep {
        let afterOpen = source.index(index, offsetBy: 2)
        guard let end = source.range(of: "?>", range: afterOpen ..< source.endIndex)?.upperBound else {
            return .reject(.malformed)
        }
        var targetEnd = afterOpen
        while targetEnd < source.endIndex, !source[targetEnd].isWhitespace, source[targetEnd] != "?" {
            targetEnd = source.index(after: targetEnd)
        }
        let target = source[afterOpen ..< targetEnd].lowercased()
        guard target == "xml", allowsXMLDecl else { return .reject(.processingInstruction(target)) }
        if let encoding = declaredEncoding(in: source[index ..< end]), encoding != "utf-8" {
            return .reject(.invalidEncoding)
        }
        return .advance(end)
    }

    private static func hasPrefix(_ source: String, from index: String.Index, _ prefix: String) -> Bool {
        guard let end = source.index(index, offsetBy: prefix.count, limitedBy: source.endIndex) else { return false }
        return source[index ..< end].lowercased() == prefix
    }
}

private final class SVGDocumentProbe: NSObject, XMLParserDelegate {
    private(set) var rejection: SVGImageRejection?
    private(set) var sawRoot = false
    private var elementCount = 0
    private var depth = 0
    private var inStyle = false
    private var styleText = ""

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName _: String?,
        attributes: [String: String] = [:]
    ) {
        guard rejection == nil else { return }
        if let limitRejection = recordElementEntry(elementName: elementName, namespaceURI: namespaceURI) {
            return reject(limitRejection, parser: parser)
        }
        let name = elementName.lowercased()
        if let elemRejection = validateElement(name: name, namespaceURI: namespaceURI, attributes: attributes) {
            return reject(elemRejection, parser: parser)
        }
        if name == "style" {
            inStyle = true
            styleText = ""
        }
    }

    private func recordElementEntry(elementName: String, namespaceURI: String?) -> SVGImageRejection? {
        elementCount += 1
        if elementCount > SVGImageValidator.maximumElementCount { return .tooManyElements(elementCount) }
        depth += 1
        if depth > SVGImageValidator.maximumDepth { return .tooDeep(depth) }
        if !sawRoot {
            sawRoot = true
            if elementName != "svg" || namespaceURI != SVGImageValidator.namespace { return .rootIsNotSVG }
        }
        return nil
    }

    private func validateElement(
        name: String,
        namespaceURI: String?,
        attributes: [String: String]
    ) -> SVGImageRejection? {
        if inStyle { return .externalStyle }
        guard let ns = namespaceURI, SVGImageValidator.allowedNamespaces.contains(ns) else {
            return .forbiddenElement(name)
        }
        if SVGImageValidator.forbiddenElements.contains(name) { return .forbiddenElement(name) }
        let isSMIL = SVGImageValidator.smilElements.contains(name)
        if isSMIL, SVGImageValidator.targetsHref(attributes) { return .smilHrefTarget }
        return SVGImageValidator.attributeRejection(attributes, isSMIL: isSMIL)
    }

    func parser(_ parser: XMLParser, didEndElement _: String, namespaceURI _: String?, qualifiedName _: String?) {
        guard rejection == nil else { return }
        if inStyle {
            if SVGImageValidator.cssContainsDisallowedReference(styleText) {
                return reject(.externalStyle, parser: parser)
            }
            inStyle = false
            styleText = ""
        }
        depth = max(0, depth - 1)
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        if inStyle { styleText += string }
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        guard inStyle else { return }
        guard let text = String(data: block, encoding: .utf8) else { return reject(.invalidEncoding, parser: parser) }
        styleText += text
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data _: String?) {
        reject(.processingInstruction(target.lowercased()), parser: parser)
    }

    func parser(_: XMLParser, resolveExternalEntityName _: String, systemID _: String?) -> Data? {
        rejection = rejection ?? .doctype
        return nil
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName _: String, value _: String?) {
        reject(.doctype, parser: parser)
    }

    func parser(
        _ parser: XMLParser, foundExternalEntityDeclarationWithName _: String, publicID _: String?, systemID _: String?
    ) {
        reject(.doctype, parser: parser)
    }

    func parser(_ parser: XMLParser, foundElementDeclarationWithName _: String, model _: String) {
        reject(.doctype, parser: parser)
    }

    func parser(
        _ parser: XMLParser, foundAttributeDeclarationWithName _: String, forElement _: String,
        type _: String?, defaultValue _: String?
    ) {
        reject(.doctype, parser: parser)
    }

    func parser(
        _ parser: XMLParser, foundUnparsedEntityDeclarationWithName _: String,
        publicID _: String?, systemID _: String?, notationName _: String?
    ) {
        reject(.doctype, parser: parser)
    }

    func parser(
        _ parser: XMLParser, foundNotationDeclarationWithName _: String, publicID _: String?, systemID _: String?
    ) {
        reject(.doctype, parser: parser)
    }

    private func reject(_ reason: SVGImageRejection, parser: XMLParser) {
        guard rejection == nil else { return }
        rejection = reason
        parser.abortParsing()
    }
}
