import AppKit

@main
struct NativeCopyProbe {
    static func main() {
        let count = 1024 * 1024
        let ascii = String(repeating: "a", count: count)
        for (name, text) in [
            ("ascii", ascii), ("late-dash", ascii + "—"), ("late-emoji", ascii + "🧪"),
            ("early-cjk", "文" + ascii), ("all-cjk", String(repeating: "文", count: count)),
        ] {
            let storage = NSTextStorage(string: text)
            let source = storage.mutableString
            for iteration in 0 ..< 13 {
                autoreleasepool {
                    let start = ProcessInfo.processInfo.systemUptime
                    let copy = ExactSourceText.nativeCopy(of: source)
                    let milliseconds = (ProcessInfo.processInfo.systemUptime - start) * 1000
                    precondition(copy?.utf8.elementsEqual(text.utf8) == true)
                    if iteration > 1 { print(String(format: "%@ %.4f", name, milliseconds)) }
                }
            }
        }
    }
}
