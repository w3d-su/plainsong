import Foundation
import WebKit

/// The network probe compares the same signed, disposable resources with and
/// without the export controller's rule. The ready message follows the image error.
private final class ReadyHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        if (message.body as? [String: Any])?["name"] as? String == "ready" { exit(EXIT_SUCCESS) }
    }
}

if CommandLine.arguments.contains("--no-rule-control") {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.userContentController.add(ReadyHandler(), name: "bridge")
    let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    guard let index = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "preview") else {
        exit(EXIT_FAILURE)
    }
    page.loadFileURL(index, allowingReadAccessTo: index.deletingLastPathComponent())
    withExtendedLifetime(page) { RunLoop.main.run(until: Date().addingTimeInterval(20)) }
    exit(EXIT_FAILURE)
}

let renderer = Process()
renderer.executableURL = Bundle.main.url(forAuxiliaryExecutable: "PlainsongPDFRenderer")
let home = NSHomeDirectory()
var environment = ["TMPDIR": NSTemporaryDirectory()]
if CommandLine.arguments.contains("--container") {
    environment["HOME"] = home
    environment["CFFIXED_USER_HOME"] = home
}

renderer.environment = environment
try renderer.run()
if CommandLine.arguments.contains("--report-pid") {
    try FileHandle.standardError.write(contentsOf: Data("RENDERER \(renderer.processIdentifier)\n".utf8))
}

renderer.waitUntilExit()
if CommandLine.arguments.contains("--profile") {
    var metrics = rusage()
    guard getrusage(RUSAGE_CHILDREN, &metrics) == 0 else { exit(EXIT_FAILURE) }
    let user = Double(metrics.ru_utime.tv_sec) * 1000 + Double(metrics.ru_utime.tv_usec) / 1000
    let system = Double(metrics.ru_stime.tv_sec) * 1000 + Double(metrics.ru_stime.tv_usec) / 1000
    let line = "PDF_USAGE \(user) \(system) \(metrics.ru_maxrss)\n"
    try FileHandle.standardError.write(contentsOf: Data(line.utf8))
}

exit(renderer.terminationStatus)
