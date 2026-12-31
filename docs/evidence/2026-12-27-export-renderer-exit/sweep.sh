#!/bin/bash
# Run from the repository root. Only the recorded schedule is reused.
set -euo pipefail
mkdir -p build
dir=$(mktemp -d build/exit-sweep.XXXXXX)
trap 'rm -f "$dir/main.swift"; rmdir "$dir"' EXIT
cat App/ExportRendererExit.swift - >"$dir/main.swift" <<'SWIFT'
let storage = NSObject()
let id = ObjectIdentifier(storage)
let now = ContinuousClock.now
var schedules = [[Double]]()
while let line = readLine() {
    let keys = line.split(separator: " ").compactMap { Double($0) }
    precondition(keys.count == 30)
    schedules.append(keys)
}
precondition(schedules.count == 16)
for lag in [0.0, 5.0, 10.0] {
    var count = 0, near = 0, remaining = 0, shifted = 0
    var waits = [Double]()
    for keys in schedules {
        for i in 1 ..< keys.count - 2 {
            let gap = keys[i + 1] - keys[i]
            let following = keys[i + 2] - keys[i + 1]
            for age in stride(from: 0.0, to: gap, by: 1.0) {
                let exit = ExportRendererExit()
                exit.recordEdit(in: id, at: now - .milliseconds(keys[i] - keys[i - 1]))
                exit.recordEdit(in: id, at: now)
                let wait = exit.arm(at: now + .milliseconds(age)) ? min(100, gap - age) : 0
                func nearKey(_ delay: Double) -> Bool {
                    let untilKey = gap - age - lag - delay
                    return (untilKey > 0 ? untilKey : untilKey + following) <= 40
                }
                count += 1
                if nearKey(0) {
                    near += 1
                    if nearKey(wait) { remaining += 1 }
                } else if nearKey(wait) { shifted += 1 }
                waits.append(wait)
            }
        }
    }
    waits.sort()
    print(lag, count, near, remaining, shifted, waits.reduce(0, +) / Double(count),
          waits[Int(0.95 * Double(count))])
}
SWIFT
python3 - <<'PY' | xcrun swift "$dir/main.swift"
import gzip, json
for line in gzip.open('docs/evidence/2026-12-22-export-typing-host-role/typing/asis.log.gz', 'rt'):
    if line.startswith('E9 TYPING JSON '):
        run = json.loads(line[15:])
        s = run['summary']
        if (s['scenario'], s['product']) == ('secondDocument', 'pdf'):
            for r in run['rounds']:
                print(*(k['scheduledMilliseconds'] for k in r['withoutExport']))
PY
