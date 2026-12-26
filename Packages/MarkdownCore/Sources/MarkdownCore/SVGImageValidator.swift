import Foundation

/// Accept or reject a user SVG before preview serves it as image data. Bytes are never rewritten.
public enum SVGImageAdmission: Equatable, Sendable { case admit, reject(SVGImageRejection) }

public enum SVGImageRejection: Equatable, Error, Sendable {
    case tooLarge(byteCount: Int, maximumByteCount: Int), invalidEncoding, doctype, malformed, rootIsNotSVG
    case forbiddenElement(String), eventHandlerAttribute(String), externalReference(String)
    case externalStyle, smilHrefTarget, processingInstruction(String), tooManyElements(Int), tooDeep(Int)
}

public enum SVGImageValidator {
    public static let maximumByteCount = 1_048_576, maximumElementCount = 50000, maximumDepth = 256
    public static let mimeType = "image/svg+xml", contentType = "image/svg+xml; charset=utf-8"
    public static let contentSecurityPolicy = "default-src 'none'; style-src 'unsafe-inline'"
    public static let namespace = "http://www.w3.org/2000/svg"

    static let allowedNamespaces: Set<String> = [
        namespace, "http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd",
        "http://www.inkscape.org/namespaces/inkscape", "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
        "http://creativecommons.org/ns#", "http://purl.org/dc/elements/1.1/",
    ]
    static let forbiddenElements: Set<String> = [
        "embed",
        "foreignobject",
        "handler",
        "iframe",
        "listener",
        "object",
        "script",
    ]
    static let smilElements: Set<String> = ["animate", "animatecolor", "animatemotion", "animatetransform", "set"]
    static let disallowedURLAttrs: Set<String> = [
        "action",
        "background",
        "base",
        "codebase",
        "formaction",
        "ping",
        "poster",
        "srcset",
    ]
    static let cssValuedAttrs: Set<String> = [
        "background-image", "border-image", "border-image-source", "clip-path", "content", "cursor", "fill", "filter",
        "list-style-image", "marker", "marker-end", "marker-mid", "marker-start", "mask", "mask-image", "shape-outside",
        "stroke", "style",
    ]
    static let smilValueAttrs: Set<String> = ["by", "from", "to", "values"]
    static let urlEdgeSpaces = CharacterSet(charactersIn: "\u{0}" ... "\u{20}")
    private static let disallowedCSSTokens = ["@import", "image-set(", "cross-fade(", "src("]
        .map { Array($0.unicodeScalars) }
    private static let urlToken = Array("url(".unicodeScalars)

    public static func admission(of data: Data) -> SVGImageAdmission {
        guard data.count <= maximumByteCount else {
            return .reject(.tooLarge(byteCount: data.count, maximumByteCount: maximumByteCount))
        }
        guard let source = String(data: data, encoding: .utf8) else { return .reject(.invalidEncoding) }
        if let issue = prologIssue(in: source) { return .reject(issue) }
        let parser = XMLParser(data: data), probe = SVGDocumentProbe()
        parser.shouldProcessNamespaces = true; parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never; parser.allowedExternalEntityURLs = []; parser.delegate = probe
        let parsed = parser.parse()
        if let rejection = probe.rejection { return .reject(rejection) }
        return parsed && probe.sawRoot ? .admit : .reject(.malformed)
    }

    static func localName(of key: String) -> String {
        (key.lastIndex(of: "}") ?? key.lastIndex(of: ":")).map { String(key[key.index(after: $0)...]) } ?? key
    }

    static func attributeRejection(_ attrs: [String: String], isSMIL: Bool) -> SVGImageRejection? {
        for (key, value) in attrs {
            let name = localName(of: key).lowercased()
            if name.count > 2, name.hasPrefix("on"), name[name.index(name.startIndex, offsetBy: 2)].isLetter {
                return .eventHandlerAttribute(name)
            }
            if disallowedURLAttrs.contains(name) { return .externalReference(name) }
            if name == "href" || name == "src", !isFragmentToken(value.trimmingCharacters(in: urlEdgeSpaces)) {
                return .externalReference(name)
            }
            if cssValuedAttrs.contains(name) || (isSMIL && smilValueAttrs.contains(name)), cssHasDisallowedRef(value) {
                return .externalStyle
            }
        }
        return nil
    }

    static func targetsHref(_ attrs: [String: String]) -> Bool {
        attrs.contains { key, val in
            guard localName(of: key).lowercased() == "attributename" else { return false }
            let target = val.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return target == "href" || target == "src" || target.hasSuffix(":href")
        }
    }

    static func isFragmentToken(_ value: some StringProtocol) -> Bool {
        let scalars = value.unicodeScalars
        return scalars.count >= 2 && scalars.first == "#" && scalars.dropFirst().allSatisfy {
            !["#", "(", ")", "\\", "/", ":", "\"", "'"].contains($0) && !$0.properties.isWhitespace
        }
    }

    private static func prologIssue(in src: String) -> SVGImageRejection? {
        var idx = src.hasPrefix("\u{FEFF}") ? src.index(after: src.startIndex) : src.startIndex
        var allowsXMLDecl = true
        func hasPrefix(_ pre: String) -> Bool {
            src.index(idx, offsetBy: pre.count, limitedBy: src.endIndex)
                .map { src[idx ..< $0].lowercased() == pre } ?? false
        }
        while let next = src[idx...].firstIndex(where: { !$0.isWhitespace }) {
            idx = next
            guard hasPrefix("<") else { return .malformed }
            if hasPrefix("<?") {
                switch inspectPI(in: src, at: idx, allowsXMLDecl: allowsXMLDecl) {
                case let .success(end): allowsXMLDecl = false; idx = end; continue
                case let .failure(err): return err
                }
            }
            allowsXMLDecl = false
            if hasPrefix("<!--") {
                guard let end = src.range(of: "-->", range: src.index(idx, offsetBy: 4) ..< src.endIndex)?.upperBound
                else { return .malformed }
                idx = end; continue
            }
            return hasPrefix("<!doctype") ? .doctype : (hasPrefix("<!") ? .malformed : nil)
        }
        return .malformed
    }

    private static func inspectPI(in src: String, at idx: String.Index,
                                  allowsXMLDecl: Bool) -> Result<String.Index, SVGImageRejection>
    {
        let after = src.index(idx, offsetBy: 2)
        guard let end = src.range(of: "?>", range: after ..< src.endIndex)?.upperBound
        else { return .failure(.malformed) }
        let targetEnd = src[after...].firstIndex { $0.isWhitespace || $0 == "?" } ?? src.endIndex
        let target = src[after ..< targetEnd].lowercased()
        guard target == "xml", allowsXMLDecl else { return .failure(.processingInstruction(target)) }
        let lowered = src[idx ..< end].lowercased()
        if let name = lowered.range(of: "encoding") {
            var rest = lowered[name.upperBound...].drop(while: \.isWhitespace)
            guard rest.first == "=" else { return .failure(.invalidEncoding) }
            rest = rest.dropFirst().drop(while: \.isWhitespace)
            guard let quote = rest.first, quote == "\"" || quote == "'",
                  rest.dropFirst().prefix(while: { $0 != quote }) == "utf-8" else { return .failure(.invalidEncoding) }
        }
        return .success(end)
    }

    static func cssHasDisallowedRef(_ css: String) -> Bool {
        let text = Array(decodeCSSEscapes(stripCSSComments(normalizeCSSNewlines(css))).lowercased().unicodeScalars)
        func find(_ needle: [Unicode.Scalar], from start: Int) -> Int? {
            guard text.count >= needle.count, start <= text.count - needle.count else { return nil }
            return (start ... text.count - needle.count).first { text[$0 ..< $0 + needle.count].elementsEqual(needle) }
        }
        if disallowedCSSTokens.contains(where: { find($0, from: 0) != nil }) { return true }
        var pos = 0
        while let start = find(urlToken, from: pos) {
            guard let close = text[(start + 4)...].firstIndex(of: ")") else { return true }
            let raw = String(String.UnicodeScalarView(text[(start + 4) ..< close]))
                .trimmingCharacters(in: urlEdgeSpaces)
            let scalars = raw.unicodeScalars
            let ref: String? = if let first = scalars.first, first == "\"" || first == "'" {
                scalars.last == first && scalars.count >= 2
                    ? String(String.UnicodeScalarView(scalars.dropFirst().dropLast()))
                    .trimmingCharacters(in: urlEdgeSpaces) : nil
            } else { scalars.contains("\"") || scalars.contains("'") ? nil : raw }
            guard let ref, isFragmentToken(ref) else { return true }
            pos = close + 1
        }
        return false
    }

    private static func normalizeCSSNewlines(_ css: String) -> String {
        guard css.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\u{0C}" }) else { return css }
        var out = String.UnicodeScalarView(), prevCR = false
        for scalar in css.unicodeScalars {
            defer { prevCR = scalar == "\r" }
            if scalar == "\r" || scalar == "\u{0C}" {
                out.append("\n")
            } else if !(scalar == "\n" && prevCR) { out.append(scalar) }
        }
        return String(out)
    }

    private static func stripCSSComments(_ css: String) -> String {
        guard css.contains("/*") else { return css }
        let scalars = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView(), idx = 0, quote: Unicode.Scalar?
        while idx < scalars.count {
            let ch = scalars[idx]
            if ch == "\\", idx + 1 < scalars.count { out.append(ch); out.append(scalars[idx + 1]); idx += 2; continue }
            if let active = quote { out.append(ch); if ch == active || ch == "\n" { quote = nil }; idx += 1; continue }
            if ch == "\"" || ch == "'" { quote = ch; out.append(ch); idx += 1; continue }
            if ch == "/", idx + 1 < scalars.count, scalars[idx + 1] == "*",
               let close = ((idx + 2) ..< (scalars.count - 1))
                   .first(where: { scalars[$0] == "*" && scalars[$0 + 1] == "/" })
            { out.append(" "); idx = close + 2; continue }
            out.append(ch); idx += 1
        }
        return String(out)
    }

    private static func decodeCSSEscapes(_ css: String) -> String {
        guard css.contains("\\") else { return css }
        let scalars = Array(css.unicodeScalars)
        var out = String.UnicodeScalarView(), idx = 0
        while idx < scalars.count {
            let ch = scalars[idx]
            guard ch == "\\", idx + 1 < scalars.count,
                  scalars[idx + 1] != "\n" else { out.append(ch); idx += 1; continue }
            var cur = idx + 1, value: UInt32 = 0, digits = 0
            while cur < scalars.count, digits < 6, let digit = scalars[cur].value.hexDigitValue {
                value = value * 16 + digit; digits += 1; cur += 1
            }
            if digits == 0 { out.append(scalars[idx + 1]); idx += 2; continue }
            if cur < scalars.count, [" ", "\t", "\n"].contains(scalars[cur]) { cur += 1 }
            out.append(value == 0 ? "\u{FFFD}" : Unicode.Scalar(value) ?? "\u{FFFD}"); idx = cur
        }
        return String(out)
    }
}

private final class SVGDocumentProbe: NSObject, XMLParserDelegate {
    private(set) var rejection: SVGImageRejection?, sawRoot = false
    private var elementCount = 0, depth = 0, inStyle = false, styleText = ""

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName _: String?, attributes: [String: String] = [:]
    ) {
        guard rejection == nil else { return }
        elementCount += 1; depth += 1
        if elementCount > SVGImageValidator
            .maximumElementCount { return reject(.tooManyElements(elementCount), parser) }
        if depth > SVGImageValidator.maximumDepth { return reject(.tooDeep(depth), parser) }
        if !sawRoot {
            sawRoot = true
            if elementName != "svg" || namespaceURI != SVGImageValidator
                .namespace { return reject(.rootIsNotSVG, parser) }
        }
        let name = elementName.lowercased()
        if inStyle { return reject(.externalStyle, parser) }
        guard let ns = namespaceURI, SVGImageValidator.allowedNamespaces.contains(ns),
              !SVGImageValidator.forbiddenElements.contains(name)
        else { return reject(.forbiddenElement(name), parser) }
        let isSMIL = SVGImageValidator.smilElements.contains(name)
        if isSMIL, SVGImageValidator.targetsHref(attributes) { return reject(.smilHrefTarget, parser) }
        if let err = SVGImageValidator.attributeRejection(attributes, isSMIL: isSMIL) { return reject(err, parser) }
        if name == "style" { inStyle = true; styleText = "" }
    }

    func parser(_ parser: XMLParser, didEndElement _: String, namespaceURI _: String?, qualifiedName _: String?) {
        guard rejection == nil else { return }
        if inStyle {
            if SVGImageValidator.cssHasDisallowedRef(styleText) { return reject(.externalStyle, parser) }
            inStyle = false; styleText = ""
        }
        depth = max(0, depth - 1)
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        if inStyle { styleText += string }
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        guard inStyle else { return }
        guard let text = String(data: block, encoding: .utf8) else { return reject(.invalidEncoding, parser) }
        styleText += text
    }

    func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data _: String?) {
        reject(.processingInstruction(target.lowercased()), parser)
    }

    func parser(_: XMLParser, resolveExternalEntityName _: String, systemID _: String?) -> Data? {
        rejection = rejection ?? .doctype; return nil
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName _: String, value _: String?) {
        reject(
            .doctype,
            parser
        )
    }

    func parser(
        _ parser: XMLParser,
        foundExternalEntityDeclarationWithName _: String,
        publicID _: String?,
        systemID _: String?
    ) {
        reject(.doctype, parser)
    }

    func parser(_ parser: XMLParser, foundElementDeclarationWithName _: String, model _: String) {
        reject(
            .doctype,
            parser
        )
    }

    func parser(
        _ parser: XMLParser,
        foundAttributeDeclarationWithName _: String,
        forElement _: String,
        type _: String?,
        defaultValue _: String?
    ) {
        reject(.doctype, parser)
    }

    func parser(
        _ parser: XMLParser,
        foundUnparsedEntityDeclarationWithName _: String,
        publicID _: String?,
        systemID _: String?,
        notationName _: String?
    ) {
        reject(.doctype, parser)
    }

    func parser(
        _ parser: XMLParser,
        foundNotationDeclarationWithName _: String,
        publicID _: String?,
        systemID _: String?
    ) {
        reject(.doctype, parser)
    }

    private func reject(_ reason: SVGImageRejection, _ parser: XMLParser) {
        guard rejection == nil else { return }
        rejection = reason; parser.abortParsing()
    }
}
