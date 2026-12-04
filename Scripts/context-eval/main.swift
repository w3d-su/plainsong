import Foundation

private let digits = Array("0123456789abcdef".utf8)

private func reference(_ path: String) -> String {
    String(decoding: path.utf8.flatMap { [digits[Int($0) / 16], digits[Int($0) % 16]] }, as: UTF8.self)
}

private func matches(_ path: String) -> Bool {
    WorkspacePathByteKey(path).asciiHex.utf8.elementsEqual(reference(path).utf8)
}

let unicode = ["é", "e\u{301}", "\u{301}", "👩🏽‍💻", "文/字", "\u{10FFFF}"]
let ascii = (0 ..< 128).map { String(UnicodeScalar($0)!) }
let paths = (0 ..< 256).map { "筆記/Release-\($0)/\(unicode[$0 % unicode.count])-Task.md" }

if CommandLine.arguments.dropFirst().first == "time" {
    let start = DispatchTime.now().uptimeNanoseconds
    var checksum = 0
    for _ in 0 ..< 120 {
        for path in paths {
            for byte in WorkspacePathByteKey(path).asciiHex.utf8 {
                checksum = (checksum &* 31) &+ Int(byte)
            }
        }
    }
    print(DispatchTime.now().uptimeNanoseconds - start, checksum)
} else {
    let scalars = stride(from: 0, through: 0x10FFFF, by: 157).compactMap(UnicodeScalar.init)
    let identities = unicode.allSatisfy { path in
        let identity = "opaque:" + path
        return WorkspaceDisplayNodeID
            .make(identity: nil, relativePath: path) == "__workspace_path_bytes__:" + reference(path)
            && WorkspaceDisplayNodeID.make(identity: identity, relativePath: path).utf8.elementsEqual(identity.utf8)
            && WorkspaceDisplayNodeID.disambiguated(identity, relativePath: path)
            == "__workspace_duplicate_identity__:" + reference(identity) + ":" + reference(path)
    }
    let results = [
        matches("") && ascii.allSatisfy(matches),
        scalars.allSatisfy { matches(String($0)) },
        unicode.allSatisfy(matches) && WorkspacePathByteKey(unicode[0]).asciiHex != WorkspacePathByteKey(unicode[1])
            .asciiHex,
        identities,
        matches(String(repeating: "p\u{0}/😀\r\nx\u{301}", count: 32768)),
    ]
    print(results.map { $0 ? "1" : "0" }.joined(separator: " "))
}
