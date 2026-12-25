import Foundation

extension SVGImageValidator {
    private static let disallowedCSSTokens = ["@import", "image-set(", "cross-fade(", "src("]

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
