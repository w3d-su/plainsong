import Foundation

/// Accept or reject a user SVG before preview serves it as an image.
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
    fileprivate static let allowedNamespaces: Set<String> = [
        namespace,
        "http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd",
        "http://www.inkscape.org/namespaces/inkscape",
        "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
        "http://creativecommons.org/ns#",
        "http://purl.org/dc/elements/1.1/",
    ]
    fileprivate static let forbiddenElements: Set<String> = [
        "embed", "foreignobject", "handler", "iframe", "listener", "object", "script",
    ]
    fileprivate static let smilElements: Set<String> = [
        "animate", "animatecolor", "animatemotion", "animatetransform", "set",
    ]
    private static let alwaysDisallowedURLAttributes: Set<String> = [
        "action", "background", "base", "codebase", "formaction", "ping", "poster", "srcset",
    ]
    private static let cssValuedAttributes: Set<String> = [
        "background-image", "border-image", "border-image-source", "clip-path", "content",
        "cursor", "fill", "filter", "list-style-image", "marker", "marker-end", "marker-mid",
        "marker-start", "mask", "mask-image", "shape-outside", "stroke", "style",
    ]
    private static let smilValueAttributes: Set<String> = ["by", "from", "to", "values"]
    private static let disallowedCSSTokens = ["@import", "image-set(", "cross-fade(", "src("]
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

    fileprivate static func localName(of key: String) -> String {
        if let brace = key.lastIndex(of: "}") { return String(key[key.index(after: brace)...]) }
        if let colon = key.lastIndex(of: ":") { return String(key[key.index(after: colon)...]) }
        return key
    }

    fileprivate static func attributeRejection(_ attributes: [String: String], isSMIL: Bool) -> SVGImageRejection? {
        for (key, value) in attributes {
            let name = localName(of: key).lowercased()
            if name.count > 2, name.hasPrefix("on"), name[name.index(name.startIndex, offsetBy: 2)].isLetter {
                return .eventHandlerAttribute(name)
            }
            if alwaysDisallowedURLAttributes.contains(name) { return .externalReference(name) }
            if (name == "href" || name == "src"), !isFragmentToken(value.trimmingCharacters(in: urlEdgeSpaces)) {
                return .externalReference(name)
            }
            let carriesCSS = cssValuedAttributes.contains(name) || (isSMIL && smilValueAttributes.contains(name))
            if carriesCSS, cssContainsDisallowedReference(value) { return .externalStyle }
        }
        return nil
    }

    fileprivate static func targetsHref(_ attributes: [String: String]) -> Bool {
        attributes.contains { key, value in
            guard localName(of: key).lowercased() == "attributename" else { return false }
            let target = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return target == "href" || target == "src" || target.hasSuffix(":href")
        }
    }

    static func isFragmentToken(_ value: some StringProtocol) -> Bool {
        let scalars = value.unicodeScalars
        guard scalars.count >= 2, scalars.first == "#" else { return false }
        return scalars.dropFirst().allSatisfy { s in
            s != "#" && s != "(" && s != ")" && s != "\\" && s != "/" && s != ":"
                && s != "\"" && s != "'" && !s.properties.isWhitespace
        }
    }

    static func cssContainsDisallowedReference(_ css: String) -> Bool {
        // Normalize newlines, strip CSS /* ... */ comments outside strings, then decode escapes.
        let stripped = strippingCSSComments(normalizingCSSNewlines(css))
        let text = Array(decodingCSSEscapes(stripped).lowercased().unicodeScalars)
        if disallowedCSSTokens.contains(where: { firstIndex(of: $0, in: text, from: 0) != nil }) { return true }
        var position = 0
        while let start = firstIndex(of: "url(", in: text, from: position) {
            let after = start + 4
            guard let close = text[after...].firstIndex(of: ")") else { return true }
            let raw = String(String.UnicodeScalarView(text[after ..< close])).trimmingCharacters(in: urlEdgeSpaces)
            guard let reference = unquotedCSSReference(raw), isFragmentToken(reference) else { return true }
            position = close + 1
        }
        return false
    }

    static func strippingCSSComments(_ css: String) -> String {
        guard css.contains("/*") else { return css }
        let scalars = Array(css.unicodeScalars)
        var output = String.UnicodeScalarView()
        var index = 0
        var quote: Unicode.Scalar?
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\\", index + 1 < scalars.count {
                output.append(scalar)
                output.append(scalars[index + 1])
                index += 2
                continue
            }
            if let activeQuote = quote {
                output.append(scalar)
                if scalar == activeQuote || scalar == "\n" { quote = nil }
                index += 1
                continue
            }
            if scalar == "\"" || scalar == "'" {
                quote = scalar
                output.append(scalar)
                index += 1
                continue
            }
            if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "*" {
                var close = index + 2
                while close + 1 < scalars.count, !(scalars[close] == "*" && scalars[close + 1] == "/") {
                    close += 1
                }
                if close + 1 < scalars.count {
                    output.append(" ")
                    index = close + 2
                    continue
                }
            }
            output.append(scalar)
            index += 1
        }
        return String(output)
    }

    static func normalizingCSSNewlines(_ css: String) -> String {
        guard css.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\u{0C}" }) else { return css }
        var output = String.UnicodeScalarView()
        var previousCR = false
        for scalar in css.unicodeScalars {
            defer { previousCR = scalar == "\r" }
            switch scalar {
            case "\r", "\u{0C}": output.append("\n")
            case "\n" where previousCR: continue
            default: output.append(scalar)
            }
        }
        return String(output)
    }

    static func decodingCSSEscapes(_ css: String) -> String {
        guard css.contains("\\") else { return css }
        var output = String.UnicodeScalarView()
        let scalars = Array(css.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            guard scalar == "\\", index + 1 < scalars.count, scalars[index + 1] != "\n" else {
                output.append(scalar)
                index += 1
                continue
            }
            var cursor = index + 1
            var value: UInt32 = 0
            var digits = 0
            while cursor < scalars.count, digits < 6, let digit = hexValue(scalars[cursor].value) {
                value = value * 16 + digit
                digits += 1
                cursor += 1
            }
            if digits == 0 {
                output.append(scalars[index + 1])
                index += 2
                continue
            }
            if cursor < scalars.count, scalars[cursor] == " " || scalars[cursor] == "\t" || scalars[cursor] == "\n" {
                cursor += 1
            }
            output.append(value == 0 ? "\u{FFFD}" : Unicode.Scalar(value) ?? "\u{FFFD}")
            index = cursor
        }
        return String(output)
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
            while index < source.endIndex, source[index].isWhitespace { index = source.index(after: index) }
            guard index < source.endIndex else { break }
            guard hasPrefix(source, from: index, "<") else { return .malformed }
            if hasPrefix(source, from: index, "<?") {
                let afterOpen = source.index(index, offsetBy: 2)
                guard let end = source.range(of: "?>", range: afterOpen ..< source.endIndex)?.upperBound else {
                    return .malformed
                }
                var targetEnd = afterOpen
                while targetEnd < source.endIndex, !source[targetEnd].isWhitespace, source[targetEnd] != "?" {
                    targetEnd = source.index(after: targetEnd)
                }
                let target = source[afterOpen ..< targetEnd].lowercased()
                guard target == "xml", allowsXMLDecl else { return .processingInstruction(target) }
                if let encoding = declaredEncoding(in: source[index ..< end]), encoding != "utf-8" {
                    return .invalidEncoding
                }
                allowsXMLDecl = false
                index = end
                continue
            }
            allowsXMLDecl = false
            if hasPrefix(source, from: index, "<!--") {
                guard let end = source.range(of: "-->", range: source.index(index, offsetBy: 4) ..< source.endIndex)?
                    .upperBound else { return .malformed }
                index = end
                continue
            }
            if hasPrefix(source, from: index, "<!doctype") { return .doctype }
            if hasPrefix(source, from: index, "<!") { return .malformed }
            return nil
        }
        return .malformed
    }

    private static func hasPrefix(_ source: String, from index: String.Index, _ prefix: String) -> Bool {
        guard let end = source.index(index, offsetBy: prefix.count, limitedBy: source.endIndex) else { return false }
        return source[index ..< end].lowercased() == prefix
    }

    private static func firstIndex(of token: String, in text: [Unicode.Scalar], from start: Int) -> Int? {
        let needle = Array(token.unicodeScalars)
        guard text.count >= needle.count, start <= text.count - needle.count else { return nil }
        return (start ... text.count - needle.count).first { text[$0 ..< $0 + needle.count].elementsEqual(needle) }
    }

    private static func hexValue(_ value: UInt32) -> UInt32? {
        switch value {
        case 0x30 ... 0x39: value - 0x30
        case 0x41 ... 0x46: value - 0x41 + 10
        case 0x61 ... 0x66: value - 0x61 + 10
        default: nil
        }
    }

    private static func unquotedCSSReference(_ raw: String) -> String? {
        let scalars = raw.unicodeScalars
        guard let first = scalars.first, first == "\"" || first == "'" else {
            return (scalars.contains("\"") || scalars.contains("'")) ? nil : raw
        }
        guard scalars.last == first, scalars.count >= 2 else { return nil }
        return String(String.UnicodeScalarView(scalars.dropFirst().dropLast())).trimmingCharacters(in: urlEdgeSpaces)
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
        elementCount += 1
        if elementCount > SVGImageValidator.maximumElementCount {
            return reject(.tooManyElements(elementCount), parser: parser)
        }
        depth += 1
        if depth > SVGImageValidator.maximumDepth { return reject(.tooDeep(depth), parser: parser) }
        if !sawRoot {
            sawRoot = true
            if elementName != "svg" || namespaceURI != SVGImageValidator.namespace {
                return reject(.rootIsNotSVG, parser: parser)
            }
        }
        let name = elementName.lowercased()
        if inStyle { return reject(.externalStyle, parser: parser) }
        guard let ns = namespaceURI, SVGImageValidator.allowedNamespaces.contains(ns) else {
            return reject(.forbiddenElement(name), parser: parser)
        }
        if SVGImageValidator.forbiddenElements.contains(name) {
            return reject(.forbiddenElement(name), parser: parser)
        }
        let isSMIL = SVGImageValidator.smilElements.contains(name)
        if isSMIL, SVGImageValidator.targetsHref(attributes) { return reject(.smilHrefTarget, parser: parser) }
        if let attrRejection = SVGImageValidator.attributeRejection(attributes, isSMIL: isSMIL) {
            return reject(attrRejection, parser: parser)
        }
        if name == "style" {
            inStyle = true
            styleText = ""
        }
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

    func parser(_: XMLParser, foundCharacters string: String) { if inStyle { styleText += string } }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        guard inStyle else { return }
        guard let text = String(data: block, encoding: .utf8) else { return reject(.invalidEncoding, parser: parser) }
        styleText += text
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data _: String?) {
        reject(.processingInstruction(target.lowercased()), parser: parser)
    }

    func parser(_: XMLParser, resolveExternalEntityName _: String, systemID _: String?) -> Data? {
        rejection = rejection ?? .doctype; return nil
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName _: String, value _: String?) { reject(.doctype, parser: parser) }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName _: String, publicID _: String?, systemID _: String?) { reject(.doctype, parser: parser) }
    func parser(_ parser: XMLParser, foundElementDeclarationWithName _: String, model _: String) { reject(.doctype, parser: parser) }
    func parser(_ parser: XMLParser, foundAttributeDeclarationWithName _: String, forElement _: String, type _: String?, defaultValue _: String?) { reject(.doctype, parser: parser) }
    func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName _: String, publicID _: String?, systemID _: String?, notationName _: String?) { reject(.doctype, parser: parser) }
    func parser(_ parser: XMLParser, foundNotationDeclarationWithName _: String, publicID _: String?, systemID _: String?) { reject(.doctype, parser: parser) }

    private func reject(_ reason: SVGImageRejection, parser: XMLParser) {
        guard rejection == nil else { return }
        rejection = reason
        parser.abortParsing()
    }
}
