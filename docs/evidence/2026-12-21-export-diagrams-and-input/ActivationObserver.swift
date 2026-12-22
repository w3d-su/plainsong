import AppKit
import Darwin

// Look up only the child PID reported by this test's signed parent.
guard CommandLine.arguments.count == 2, let pid = pid_t(CommandLine.arguments[1]), pid > 1 else {
    exit(EXIT_FAILURE)
}
let start = Date()
var known = 0
var unknown = 0
var unexpected = 0
while kill(pid, 0) == 0, Date().timeIntervalSince(start) < 20 {
    if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
        known += 1
        if app.activationPolicy != .prohibited || app.isActive { unexpected += 1 }
    } else {
        unknown += 1
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
}
print(known, unknown, unexpected)
