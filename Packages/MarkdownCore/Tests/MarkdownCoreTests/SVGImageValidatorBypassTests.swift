import Foundation
import MarkdownCore
import XCTest

/// PR #229 review: inputs that reached WebKit with a different meaning than the
/// validator saw (nested style, CSS escapes, SMIL values, declared encodings).
final class SVGImageValidatorBypassTests: XCTestCase {
    private static let open = #"<svg xmlns="http://www.w3.org/2000/svg">"#

    func testNestedStyleAndStyleChildrenAreRejected() {
        assertRejected(.externalStyle, [
            "nested style": "<style>@import url(https://x.invalid/a.css); <style/></style>",
            "nested style after text": "<style>rect{fill:url(https://x.invalid/a)}<style>a{}</style></style>",
            "element in style": "<style><g/></style>",
        ])
        XCTAssertEqual(admission(body: "<style>rect{fill:url(#a)}</style><style>g{}</style>"), .admit)
    }

    func testCSSEscapesAndResourceFunctionsAreRejected() {
        assertRejected(.externalStyle, [
            "escaped url": #"<style>rect{fill:u\72l(https://x.invalid/a)}</style>"#,
            "escaped url with space": #"<style>rect{fill:u\72 l(https://x.invalid/a)}</style>"#,
            "escaped import": #"<style>@\69mport "https://x.invalid/a.css";</style>"#,
            "escaped letter": #"<style>@i\mport "https://x.invalid/a.css";</style>"#,
            "image-set": #"<style>rect{fill:image-set("https://x.invalid/a.png" 1x)}</style>"#,
            "webkit image-set": #"<style>rect{fill:-webkit-image-set("https://x.invalid/a.png" 1x)}</style>"#,
            "cross-fade": #"<style>rect{fill:cross-fade("https://x.invalid/a.png", red 50%)}</style>"#,
            "style attribute import": #"<rect style="@import 'https://x.invalid/a.css'"/>"#,
            "style attribute escape": #"<rect style="fill:\75 rl(https://x.invalid/a)"/>"#,
        ])
    }

    func testCSSNewlineFormsAfterAnEscapeAreRejected() {
        // XML character references keep CR and CRLF out of line-end normalization.
        assertRejected(.externalStyle, [
            "escape then CRLF in style": #"<style>@\69&#13;&#10;mport "https://x.invalid/a.css";</style>"#,
            "escape then CR in style": #"<style>rect{fill:\75&#13;rl(https://x.invalid/a)}</style>"#,
            "escape then CRLF in attribute": #"<rect style="fill:\75&#13;&#10;rl(https://x.invalid/a)"/>"#,
            "marker shorthand": #"<path marker="url(https://x.invalid/a)"/>"#,
        ])
        XCTAssertEqual(admission(body: #"<path marker="url(#m)"/>"#), .admit)
        XCTAssertEqual(admission(body: "<style>.a{fill:url(#g)}&#13;&#10;.b{}</style>"), .admit)
    }

    /// URL parsing trims only C0 controls and space, so a fragment preceded by NBSP or
    /// another Unicode space is a relative path to WebKit, not a same-document reference.
    func testUnicodeSpacesBeforeAFragmentAreNotTrimmed() {
        assertRejected(.externalStyle, [
            "NBSP in url()": #"<rect fill="url(&#160;#a)"/>"#,
            "ideographic space in quoted url()": #"<style>rect{fill:url("&#12288;#a")}</style>"#,
            "escaped NBSP in url()": #"<rect style="fill:url(\a0 #a)"/>"#,
            "NBSP after an escaped space": #"<rect fill="url(\20&#160;#a)"/>"#,
            "NBSP after an escaped space, quoted": #"<rect fill='url("\20&#160;#a")'/>"#,
            "line separator after an escaped space": #"<style>rect{fill:url(\20&#8232;#a)}</style>"#,
        ])
        XCTAssertEqual(
            admission(body: #"<use href="&#160;#a"/>"#),
            .reject(.externalReference("href"))
        )
        XCTAssertEqual(
            admission(body: #"<use xmlns:xlink="http://www.w3.org/1999/xlink" xlink:href="&#8195;#a"/>"#),
            .reject(.externalReference("href"))
        )
        XCTAssertEqual(admission(body: #"<rect fill="url( #a )"/><use href=" #a "/>"#), .admit)
        XCTAssertEqual(admission(body: "<style>rect{fill:url(&#9;'#a'&#10;)}</style>"), .admit)
    }

    func testCombiningMarksCannotHideCSSTokens() {
        // `(` + U+0301 is one grapheme; CSS still reads a `url(` function.
        assertRejected(.externalStyle, [
            "combining mark after url(": #"<rect fill="url(&#769;#a)"/>"#,
            "combining mark after a quote": #"<rect fill='url("&#769;#a")'/>"#,
            "combining mark in a fragment's closing quote": ##"<rect fill='url("#a"&#769;)'/>"##,
        ])
        // Not a working load in CSS (the mark starts an identifier, or joins the
        // at-keyword's name); the scalar scan rejects it anyway.
        assertRejected(.externalStyle, [
            "combining mark after image-set(": #"<style>rect{fill:image-set(&#769;"https://a.test/a.png" 1x)}</style>"#,
            "combining mark after @import": #"<style>@import&#769; "https://example.com/a.css";</style>"#,
        ])
        XCTAssertEqual(admission(body: #"<rect fill="url(#a)"/><rect fill="url(#e&#769;)"/>"#), .admit)
    }

    func testEscapedFontNamesAndFragmentsStayAdmitted() {
        // Illustrator writes CJK font families as CSS escapes.
        XCTAssertEqual(
            admission(body: #"<text style="font-family:'\5FAE\8F6F\96C5\9ED1'">x</text>"#),
            .admit
        )
        XCTAssertEqual(admission(body: #"<style>.a{font-family:"\5B8B\4F53";fill:url(#g)}</style>"#), .admit)
    }

    func testSMILValueAttributesAreScannedAsCSS() {
        assertRejected(.externalStyle, [
            "values": #"<rect><animate attributeName="fill" values="red;url(https://x.invalid/a)"/></rect>"#,
            "set to": #"<rect><set attributeName="fill" to="url(https://x.invalid/a)"/></rect>"#,
            "from": #"<rect><animate attributeName="style" from="fill:url(https://x.invalid/a)"/></rect>"#,
            "by": #"<rect><animate attributeName="stroke" by="url(https://x.invalid/a)"/></rect>"#,
        ])
        let fragments = #"<animate attributeName="fill" from="url(#a)" to="url(#b)" values="url(#a);url(#b)"/>"#
        XCTAssertEqual(admission(body: "<rect>\(fragments)</rect>"), .admit)
        XCTAssertEqual(admission(body: #"<rect><animate attributeName="opacity" values="0;1"/></rect>"#), .admit)
    }

    func testDeclaredEncodingMustBeUTF8() {
        for encoding in ["ISO-8859-1", "Shift_JIS", "UTF-7", "UTF-16", "utf8"] {
            let xml = #"<?xml version="1.0" encoding="\#(encoding)"?>"# + Self.open + "</svg>"
            XCTAssertEqual(SVGImageValidator.admission(of: Data(xml.utf8)), .reject(.invalidEncoding), encoding)
        }
        let malformed = #"<?xml version="1.0" encoding=utf-8?>"# + Self.open + "</svg>"
        XCTAssertEqual(SVGImageValidator.admission(of: Data(malformed.utf8)), .reject(.invalidEncoding))
        for declaration in [
            #"<?xml version="1.0" encoding="utf-8"?>"#,
            #"<?xml version='1.0' encoding = 'UTF-8' ?>"#,
            #"<?xml version="1.0"?>"#,
        ] {
            let xml = declaration + Self.open + "</svg>"
            XCTAssertEqual(SVGImageValidator.admission(of: Data(xml.utf8)), .admit, declaration)
        }
    }

    func testInvalidUTF8IsRejected() {
        var data = Data(Self.open.utf8)
        data.append(contentsOf: [0xC3, 0x28])
        data.append(Data("</svg>".utf8))
        XCTAssertEqual(SVGImageValidator.admission(of: data), .reject(.invalidEncoding))
    }

    func testDoctypeAfterBOMDeclarationOrCommentIsRejected() {
        let svg = Self.open + "</svg>"
        for prefix in [
            "\u{FEFF}<!DOCTYPE svg>",
            #"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE svg>"#,
            "<!-- exported --><!DOCTYPE svg>",
            "\u{FEFF}<?xml version=\"1.0\"?>\n<!-- c -->\n<!doctype svg>",
        ] {
            XCTAssertEqual(SVGImageValidator.admission(of: Data((prefix + svg).utf8)), .reject(.doctype), prefix)
        }
    }

    func testExternalAndParameterEntitiesAreRejected() {
        for doctype in [
            #"<!DOCTYPE svg [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>"#,
            #"<!DOCTYPE svg [<!ENTITY % p SYSTEM "file:///etc/passwd"> %p;]>"#,
            #"<!DOCTYPE svg SYSTEM "file:///etc/passwd">"#,
        ] {
            let xml = doctype + Self.open + "</svg>"
            XCTAssertEqual(SVGImageValidator.admission(of: Data(xml.utf8)), .reject(.doctype), doctype)
        }
    }

    func testBodyProcessingInstructionAndUppercaseRootAreRejected() {
        XCTAssertEqual(admission(body: "<?foo bar?>"), .reject(.processingInstruction("foo")))
        XCTAssertEqual(
            SVGImageValidator.admission(of: Data(#"<SVG xmlns="http://www.w3.org/2000/svg"></SVG>"#.utf8)),
            .reject(.rootIsNotSVG)
        )
    }

    func testMIMETypeAndContentTypeKeepSeparateRoles() {
        XCTAssertEqual(SVGImageValidator.mimeType, "image/svg+xml")
        XCTAssertEqual(SVGImageValidator.contentType, "image/svg+xml; charset=utf-8")
    }

    /// CSS reads no comment inside an unquoted `url(`, so a check that removes comments first misses
    /// the second load here.
    func testCSSCommentsCannotHideALoad() {
        let hidden = "fill:url(/*);background:url(https://evil.invalid/a.png);x:*/#a)"
        assertRejected(.externalStyle, [
            "load behind a comment opener": "<style>a{\(hidden)}</style>",
            "load behind a comment opener in an attribute": "<rect style=\"\(hidden)\"/>",
            "escaped load behind a comment opener":
                #"<style>a{fill:\75rl(/*);x:u\72l(//evil.invalid);y:*/#a)}</style>"#,
            "empty comment before a fragment": "<style>a{fill:url(/**/#a)}</style>",
            "comment before a fragment": "<style>rect{fill:url(/* ok */#a)}</style>",
        ])
        XCTAssertEqual(admission(body: "<style>/* ok */ rect{fill:url(#a)}</style>"), .admit)
    }

    /// Design tools leave metadata in their own namespaces. It draws nothing, and every element still
    /// passes the name, attribute and CSS checks.
    func testForeignMetadataStaysAdmitted() {
        let rdf = #"xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#""#
        let work = #"<cc:Work xmlns:cc="http://web.resource.org/cc/" rdf:about=""/>"#
        let event = #"xmlns:stEvt="http://ns.adobe.com/xap/1.0/sType/ResourceEvent#""#
        for body in [
            #"<defs><bx:grid xmlns:bx="https://boxy-svg.com" x="0" y="0" width="5" height="5"/></defs>"#,
            #"<metadata><rdf:RDF \#(rdf)>\#(work)</rdf:RDF></metadata>"#,
            #"<metadata><sfw xmlns="http://ns.adobe.com/SaveForWeb/1.0/"><slices/></sfw></metadata>"#,
            #"<metadata><x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF \#(rdf)/></x:xmpmeta></metadata>"#,
            #"<metadata><rdf:RDF \#(rdf)><rdf:li \#(event) stEvt:action="saved"/></rdf:RDF></metadata>"#,
            #"<g xmlns="http://vendor.invalid/ns"/>"#,
            #"<g content="&lt;mxfile&gt;fill=url(https://x.invalid/a.png)&lt;/mxfile&gt;"/>"#,
            // HTML attributes that load nothing on an SVG element.
            ##"<svg background="#fff"/>"##,
            #"<image srcset="https://x.invalid/a.png 2x"/>"#,
        ] {
            XCTAssertEqual(admission(body: body), .admit, body)
        }
        XCTAssertEqual(
            admission(body: #"<v:script xmlns:v="http://vendor.invalid/ns"/>"#), .reject(.forbiddenElement("script"))
        )
        XCTAssertEqual(
            admission(body: #"<v:g xmlns:v="http://vendor.invalid/ns" href="https://x.invalid/"/>"#),
            .reject(.externalReference("href"))
        )
    }

    func testXHTMLElementsExternalAttributesAndCSSCommentsAreRejected() {
        XCTAssertEqual(
            admission(body: #"<img xmlns="http://www.w3.org/1999/xhtml" srcset="https://x.invalid/a.png"/>"#),
            .reject(.forbiddenElement("img"))
        )
        XCTAssertEqual(
            admission(body: #"<video xmlns="http://www.w3.org/1999/xhtml" poster="https://x.invalid/a.png"/>"#),
            .reject(.forbiddenElement("video"))
        )
        XCTAssertEqual(
            admission(body: ##"<g xml:base="https://x.invalid/"><use href="#a"/></g>"##),
            .reject(.externalReference("base"))
        )
        assertRejected(.externalStyle, [
            "background-image attr": #"<rect background-image="url(https://x.invalid/a.png)"/>"#,
            "mask-image attr": #"<rect mask-image="url(https://x.invalid/a.png)"/>"#,
            "shape-outside attr": #"<rect shape-outside="url(https://x.invalid/a.png)"/>"#,
            "css comment closing paren": #"<style>rect{fill:url(/*)*/https://x.invalid/a)}</style>"#,
            "quoted comment open does not hide url": #"<style>a{content:"/*"} b{fill:url(https://x.invalid/a)}</style>"#,
        ])
    }

    private func admission(body: String) -> SVGImageAdmission {
        SVGImageValidator.admission(of: Data((Self.open + body + "</svg>").utf8))
    }

    private func assertRejected(
        _ rejection: SVGImageRejection,
        _ cases: [String: String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for (name, body) in cases.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(admission(body: body), .reject(rejection), name, file: file, line: line)
        }
    }
}
