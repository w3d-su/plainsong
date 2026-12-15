import Foundation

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
