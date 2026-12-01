import Foundation
import XCTest

/// The idle-keystroke probe's options, from `PLAINSONG_IDLE_KEYSTROKE_*` (`TEST_RUNNER_…`
/// in the xcodebuild environment). A malformed value, an unknown option or a duplicate
/// list entry fails the run: a diagnostic probe that dropped an arm or an idle it could
/// not parse would report on fewer trials than were asked for, or pass on none.
struct IdleKeystrokeOptions: Equatable {
    struct Invalid: Error, CustomStringConvertible {
        let description: String
    }

    static let prefix = "PLAINSONG_IDLE_KEYSTROKE_"
    static let names: Set<String> = [
        "IDLES_MS", "KEYSTROKES", "REPETITIONS", "ARMS", "FIXTURE", "PROFILE_SECONDS", "HEAP", "REGIONS", "MEMORY",
    ]

    let idles: [Double]
    let keystrokes: Int
    let repetitions: Int
    /// Arms, each run at every idle in every repetition, in seeded random order.
    let arms: [IdleKeystrokeArm]
    let fixture: String
    let profileSeconds: Double?
    /// `…_HEAP=1`: name the blocks on the malloc pages the first keystroke decompressed.
    /// A heap trial types that one keystroke and walks the heap right after it.
    let heapAttribution: Bool
    /// `…_REGIONS=1`: count pages per VM region tag around the first keystroke.
    let regionCensus: Bool
    /// `…_MEMORY=1`: process memory snapshots around the idle and each keystroke.
    let memory: Bool

    /// Whether a VM region walk runs right before the first keystroke, so its timing and
    /// core placement are not the editor's.
    var perturbsFirstKeystroke: Bool {
        heapAttribution || regionCensus
    }

    var recordsMemory: Bool {
        memory || perturbsFirstKeystroke || arms.contains { $0 != .none }
    }

    init(environment: [String: String]) throws {
        // `PLAINSONG_IDLE…` catches a misspelt prefix as well as a misspelt name.
        let unknown = environment.keys.filter {
            $0.hasPrefix("PLAINSONG_IDLE")
                && !($0.hasPrefix(Self.prefix) && Self.names.contains(String($0.dropFirst(Self.prefix.count))))
        }
        guard unknown.isEmpty else {
            throw Invalid(description: "unknown option \(unknown.sorted().joined(separator: ", "))")
        }
        func value(_ name: String) -> String? {
            environment[Self.prefix + name]
        }
        func flag(_ name: String) throws -> Bool {
            switch value(name) {
            case nil, "0": false
            case "1": true
            case let other?: throw Invalid(description: "\(Self.prefix + name) must be 0 or 1, not \"\(other)\"")
            }
        }
        func list<Element: Equatable>(
            _ name: String, default fallback: String, parse: (String) -> Element?
        ) throws -> [Element] {
            var elements: [Element] = []
            for item in (value(name) ?? fallback).split(separator: ",", omittingEmptySubsequences: false) {
                let text = item.trimmingCharacters(in: .whitespaces)
                guard let element = parse(text) else {
                    throw Invalid(description: "\(Self.prefix + name): \"\(text)\" is not a valid entry")
                }
                guard !elements.contains(element) else {
                    throw Invalid(description: "\(Self.prefix + name) lists \"\(text)\" twice")
                }
                elements.append(element)
            }
            return elements
        }
        func integer(_ name: String, default fallback: Int, accepts range: ClosedRange<Int>) throws -> Int {
            guard let text = value(name) else { return fallback }
            guard let number = Int(text), range.contains(number) else {
                throw Invalid(description: "\(Self.prefix + name) must be an integer in \(range), not \"\(text)\"")
            }
            return number
        }

        heapAttribution = try flag("HEAP")
        regionCensus = try flag("REGIONS")
        memory = try flag("MEMORY")
        // At most an hour: `.milliseconds` traps on a value past `Int64`'s range.
        idles = try list("IDLES_MS", default: "100,1000,2000,5000,10000,20000") { text in
            Double(text).flatMap { $0 >= 0 && $0 <= 3_600_000 ? $0 : nil }
        }
        arms = try list("ARMS", default: "none") { IdleKeystrokeArm(rawValue: $0) }
        // The summary compares the first keystroke with the next ones, so a timing trial
        // needs two. A heap trial stops after the first, which its walk then follows.
        keystrokes = try heapAttribution
            ? integer("KEYSTROKES", default: 1, accepts: 1 ... 1)
            : integer("KEYSTROKES", default: 10, accepts: 2 ... 1000)
        repetitions = try integer("REPETITIONS", default: 6, accepts: 1 ... 1000)
        fixture = value("FIXTURE") ?? "large-1mb.md"
        guard !fixture.isEmpty, !fixture.contains("/") else {
            throw Invalid(description: "\(Self.prefix)FIXTURE must name a file in Fixtures, not \"\(fixture)\"")
        }
        if let text = value("PROFILE_SECONDS") {
            guard let seconds = Double(text), seconds > 0, seconds <= 3600 else {
                throw Invalid(description: "\(Self.prefix)PROFILE_SECONDS must be in (0, 3600], not \"\(text)\"")
            }
            profileSeconds = seconds
        } else {
            profileSeconds = nil
        }
    }
}

/// The option parser runs in every test pass: the probe that uses it is opt-in.
final class IdleKeystrokeOptionsTests: XCTestCase {
    private func options(_ values: [String: String]) throws -> IdleKeystrokeOptions {
        try IdleKeystrokeOptions(environment: Dictionary(uniqueKeysWithValues: values.map {
            (IdleKeystrokeOptions.prefix + $0.key, $0.value)
        }))
    }

    func testDefaultsDescribeTheTimingSweep() throws {
        let defaults = try options([:])
        XCTAssertEqual(defaults.idles, [100, 1000, 2000, 5000, 10000, 20000])
        XCTAssertEqual(defaults.keystrokes, 10)
        XCTAssertEqual(defaults.repetitions, 6)
        XCTAssertEqual(defaults.arms, [.none])
        XCTAssertEqual(defaults.fixture, "large-1mb.md")
        XCTAssertNil(defaults.profileSeconds)
        XCTAssertFalse(defaults.perturbsFirstKeystroke)
        XCTAssertFalse(defaults.recordsMemory)
    }

    func testListsAndFlagsParse() throws {
        let parsed = try options([
            "IDLES_MS": " 0, 1200 ,20000", "ARMS": "none,keepWarm,regionWalk", "REPETITIONS": "2",
            "KEYSTROKES": "5", "MEMORY": "1", "REGIONS": "0", "PROFILE_SECONDS": "1.5",
        ])
        XCTAssertEqual(parsed.idles, [0, 1200, 20000])
        XCTAssertEqual(parsed.arms, [.none, .keepWarm, .regionWalk])
        XCTAssertEqual(parsed.repetitions, 2)
        XCTAssertEqual(parsed.keystrokes, 5)
        XCTAssertTrue(parsed.memory)
        XCTAssertFalse(parsed.regionCensus)
        XCTAssertEqual(parsed.profileSeconds, 1.5)
    }

    func testHeapAttributionTypesOneKeystroke() throws {
        let heap = try options(["HEAP": "1"])
        XCTAssertEqual(heap.keystrokes, 1)
        XCTAssertTrue(heap.perturbsFirstKeystroke)
        XCTAssertTrue(heap.recordsMemory)
        XCTAssertNoThrow(try options(["HEAP": "1", "KEYSTROKES": "1"]))
        XCTAssertThrowsError(try options(["HEAP": "1", "KEYSTROKES": "10"]))
    }

    func testMalformedOptionsFail() {
        let malformed: [[String: String]] = [
            ["ARMS": "bogus"], ["ARMS": "none,bogus"], ["ARMS": ""], ["ARMS": "none,,keepWarm"],
            ["ARMS": "none,none"], ["IDLES_MS": "abc"], ["IDLES_MS": ""], ["IDLES_MS": "-5"],
            ["IDLES_MS": "nan"], ["IDLES_MS": "inf"], ["IDLES_MS": "100,100"], ["REPETITIONS": "0"],
            ["REPETITIONS": "-1"], ["REPETITIONS": "two"], ["KEYSTROKES": "1"], ["KEYSTROKES": "2.5"],
            ["HEAP": "true"], ["REGIONS": "yes"], ["MEMORY": ""], ["PROFILE_SECONDS": "0"],
            ["PROFILE_SECONDS": "soon"], ["FIXTURE": ""], ["FIXTURE": "../agent.md"], ["ARM": "keepWarm"],
            ["IDLES_MS": "1e300"], ["IDLES_MS": "3600001"], ["KEYSTROKES": "1001"], ["PROFILE_SECONDS": "1e300"],
        ]
        for values in malformed {
            XCTAssertThrowsError(try options(values), "\(values)")
        }
        XCTAssertThrowsError(try IdleKeystrokeOptions(environment: ["PLAINSONG_IDLE_KEYSTROKES_ARMS": "bogus"]))
        XCTAssertNoThrow(try IdleKeystrokeOptions(environment: ["PLAINSONG_RUN_IDLE_KEYSTROKE_PROBE": "1"]))
    }
}
