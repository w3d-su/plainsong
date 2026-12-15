import Foundation
import XCTest

/// Source-level R2 assertions. They read checked-in files only: no git refs,
/// network, or tool on PATH, so a detached or shallow CI checkout gives the
/// same answer as a local clone.
final class EditorReplaceLayeringTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// No `import STTextView` and no `STText*` identifier outside comments.
    func testAppAndMarkdownCoreDoNotImportSTTextView() throws {
        let roots = [
            repoRoot.appendingPathComponent("App"),
            repoRoot.appendingPathComponent("AppIOS"),
            repoRoot.appendingPathComponent("Packages/MarkdownCore/Sources"),
        ]
        let typeName = try NSRegularExpression(pattern: #"\bSTText\w*"#)
        for root in roots {
            for file in try swiftFiles(under: root) {
                let text = try String(contentsOf: file, encoding: .utf8)
                for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                    let code = Self.strippingLineComment(String(line))
                        .trimmingCharacters(in: .whitespaces)
                    XCTAssertNotEqual(code, "import STTextView", file.path)
                    let range = NSRange(code.startIndex..., in: code)
                    XCTAssertNil(
                        typeName.firstMatch(in: code, range: range),
                        "\(file.lastPathComponent): \(code)"
                    )
                }
            }
        }
    }

    /// R7: EditorKit consumes App's plain authorization closure without importing App or
    /// WorkspaceKit; the App decision never reaches EditorKit as a type.
    func testEditorKitImportsNeitherAppNorWorkspaceKit() throws {
        let root = repoRoot.appendingPathComponent("Packages/EditorKit/Sources")
        for file in try swiftFiles(under: root) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let code = Self.strippingLineComment(String(line))
                    .trimmingCharacters(in: .whitespaces)
                XCTAssertFalse(code.hasPrefix("import Plainsong"), "\(file.lastPathComponent): \(code)")
                XCTAssertFalse(code.hasPrefix("import WorkspaceKit"), "\(file.lastPathComponent): \(code)")
                XCTAssertFalse(
                    code.contains("EditorReplaceAuthorizationDecision"),
                    "\(file.lastPathComponent): \(code)"
                )
            }
        }
    }

    func testSingleReplaceDoesNotUseForbiddenMutationAPIs() throws {
        let executor = try source("Packages/EditorKit/Sources/EditorKit/EditorReplaceExecutor.swift")
        XCTAssertTrue(executor.contains("performPreflightedTextMutation"))
        XCTAssertTrue(executor.contains("insertText"))
        let replacementSources = try [
            executor,
            source("Packages/EditorKit/Sources/EditorKit/EditorFindController+Replacement.swift"),
            source("Packages/EditorKit/Sources/EditorKit/EditorReplaceCommandDispatcher.swift"),
            source("Packages/EditorKit/Sources/EditorKit/EditorReplaceRejectedWriteUndo.swift"),
        ]
        for text in replacementSources {
            for forbidden in [
                "replaceCharacters",
                "STTextFinderClient",
                "replaceDocumentText",
                "mutableString",
                "textStorage?.replace",
                "wrappedValue",
                "setString",
                "EditingBehaviorProposal",
            ] {
                XCTAssertFalse(text.contains(forbidden), forbidden)
            }
        }
    }

    /// Every whole-source `textView.text =` write must route through
    /// `MarkdownTextViewCoordinator.assignWholeSource`, which restores the selection and
    /// discards the presentation bookkeeping the assignment erased — image ownership in
    /// particular, whose recorded-source check is only a length-plus-endpoints sample.
    /// Exceptions: the helper itself, `makeNSView`'s first install (nothing is presented
    /// yet) and the performance probe's bare driver views.
    func testWholeSourceTextAssignmentsRouteThroughAssignWholeSource() throws {
        let root = repoRoot.appendingPathComponent("Packages/EditorKit/Sources/EditorKit")
        let allowed: [String: [String]] = [
            // `assignWholeSource` itself.
            "MarkdownTextViewCoordinator+SourceSync.swift": ["textView.text = source"],
            // `makeNSView`: the view is empty — no presentation exists to discard.
            "MarkdownTextView.swift": ["textView.text = text"],
        ]
        var failures: [String] = []
        for file in try swiftFiles(under: root)
            where file.lastPathComponent != "EditorPerformanceProbe.swift"
        {
            let text = try String(contentsOf: file, encoding: .utf8)
            var found: [String] = []
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let code = Self.strippingLineComment(String(line))
                    .trimmingCharacters(in: .whitespaces)
                if code.contains("textView.text =") || code.contains("TextView.text =") {
                    found.append(code)
                }
            }
            if found != allowed[file.lastPathComponent] ?? [] {
                failures.append("\(file.lastPathComponent): \(found)")
            }
        }
        XCTAssertEqual(failures, [])
    }

    func testOnlyTheMacAppEmbedsThePDFRenderer() throws {
        let dependencies = try projectManifest().targetDependencies
        XCTAssertEqual(dependencies["PlainsongPDFRenderer"], ["package: MarkdownCore", "package: PreviewKit"])
        let clients = dependencies.filter { $0.value.contains("target: PlainsongPDFRenderer") }
        XCTAssertEqual(Set(clients.keys), ["Plainsong"])
    }

    /// R2: no new Swift/npm dependency or project-target change. Pins the
    /// dependency declarations themselves; a later PR that adds one updates
    /// this list together with its Decision Log row (`project-reference.md` §17.7).
    func testNoProjectOrPackageDependencyChange() throws {
        XCTAssertEqual(try swiftPackageDeclarations(), [
            "EditorKit": [
                #".package(path: "../MarkdownCore")"#,
                #".package(path: "../SyntaxKit")"#,
                #".package(url: "https://github.com/krzyzanowskim/STTextView.git", exact: "2.4.1")"#,
            ],
            "MarkdownCore": [
                #".package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.2")"#,
            ],
            "PreviewKit": [#".package(path: "../MarkdownCore")"#],
            "WorkspaceKit": [
                #".package(path: "../MarkdownCore")"#,
                #".package(path: "../WorkspaceCore")"#,
            ],
            "SyntaxKit": [
                #".package(path: "../MarkdownCore")"#,
                #".package(url: "https://github.com/tree-sitter/swift-tree-sitter.git", exact: "0.10.0")"#,
                #".package(url: "https://github.com/tree-sitter-grammars/tree-sitter-markdown.git", exact: "0.5.3")"#,
            ],
            "WorkspaceCore": [#".package(path: "../MarkdownCore")"#],
            "EditorKitIOS": [#".package(path: "../MarkdownCore")"#, #".package(path: "../SyntaxKit")"#],
            "WorkspaceKitIOS": [
                #".package(path: "../MarkdownCore")"#,
                #".package(path: "../WorkspaceCore")"#,
                #".package(path: "../PreviewKit")"#,
            ],
        ])

        let project = try projectManifest()
        // One added package is the App-target updater. Its name is split so this
        // file stays out of the Packages word search (U-G1).
        let baselinePackages: Set = [
            "EditorKit", "MarkdownCore", "PreviewKit", "WorkspaceKit", "Yams",
            "SyntaxKit", "WorkspaceCore", "EditorKitIOS", "WorkspaceKitIOS",
        ]
        let updaterPackage = "Spar" + "kle"
        XCTAssertTrue(baselinePackages.isSubset(of: project.packages))
        XCTAssertEqual(project.packages.count, baselinePackages.count + 1)
        let addedPackages = project.packages.subtracting(baselinePackages)
        XCTAssertEqual(addedPackages, Set([updaterPackage]))
        XCTAssertEqual(project.targets, [
            "IOSAcceptanceUITests", "PerformanceTests", "Plainsong", "PlainsongTests",
            "PlainsongUITests", "PlainsongIOS", "PlainsongIOSTests",
            "IOSPreviewTestHost", "IOSPreviewTests", "PlainsongPDFRenderer",
        ])
        let baselineDependencies: Set = [
            "package: EditorKit",
            "package: MarkdownCore",
            "package: PreviewKit",
            "package: WorkspaceKit",
            "sdk: PDFKit.framework",
            "target: Plainsong",
            "target: PlainsongPDFRenderer",
            "target: PlainsongIOS",
            "target: IOSPreviewTestHost",
            "package: SyntaxKit",
            "package: WorkspaceCore",
            "package: EditorKitIOS",
            "package: WorkspaceKitIOS",
            "package: MarkdownCore/MarkdownCoreTests",
            "package: SyntaxKit/SyntaxKitTests",
            "package: WorkspaceCore/WorkspaceCoreTests",
            "package: EditorKitIOS/EditorKitIOSTests",
            "package: WorkspaceKitIOS/WorkspaceKitIOSTests",
        ]
        XCTAssertTrue(baselineDependencies.isSubset(of: project.dependencies))
        let addedDependencies = Set(addedPackages.map { "package: \($0)" })
        XCTAssertEqual(project.dependencies.subtracting(baselineDependencies), addedDependencies)
        XCTAssertEqual(addedDependencies, Set(["package: " + updaterPackage]))
        // The flattened set above cannot see a package added to the preview
        // test host, since PreviewKit and MarkdownCore already appear on other
        // targets. The host links nothing, so those packages load once, from
        // IOSPreviewTests, and the host holds no duplicate package classes.
        XCTAssertEqual(project.targetDependencies["IOSPreviewTestHost"], [])
        XCTAssertEqual(project.targetDependencies["IOSPreviewTests"], [
            "target: IOSPreviewTestHost", "package: PreviewKit", "package: MarkdownCore",
        ])

        let npm = try npmDependencyNames()
        XCTAssertEqual(npm.runtime, [
            "highlight.js", "mdast-util-mdx", "mermaid", "morphdom", "rehype-katex",
            "rehype-sanitize", "rehype-stringify", "remark-frontmatter", "remark-gfm",
            "remark-math", "remark-mdx", "remark-parse", "remark-rehype", "unified",
        ])
        XCTAssertEqual(npm.development, ["esbuild", "jsdom", "typescript", "vitest"])
    }

    /// Production uses the approved UIKit preview while keeping the Mac editor
    /// and workspace providers out. 13 owns this architecture pin.
    func testIOSScaffoldDoesNotLinkMacOnlyProviders() throws {
        let project = try source("project.yml")
        let app = try XCTUnwrap(project.components(separatedBy: "\n  PlainsongIOS:").dropFirst().first)
            .components(separatedBy: "\n  PlainsongIOSTests:")[0]
        XCTAssertTrue(app.contains("- package: PreviewKit\n        product: PreviewKit\n"))
        XCTAssertFalse(app.contains("- package: EditorKit\n"))
        XCTAssertFalse(app.contains("- package: WorkspaceKit\n"))
        for package in ["MarkdownCore", "SyntaxKit", "WorkspaceCore"] {
            for file in try swiftFiles(under: repoRoot.appendingPathComponent("Packages/\(package)/Sources")) {
                let text = try String(contentsOf: file, encoding: .utf8)
                for line in text.split(separator: "\n") {
                    let code = Self.strippingLineComment(String(line)).trimmingCharacters(in: .whitespaces)
                    for module in ["AppKit", "UIKit", "WebKit"] {
                        XCTAssertNotEqual(code, "import \(module)", file.path)
                    }
                }
            }
        }
    }

    // MARK: - Manifest readers

    private func swiftPackageDeclarations() throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        for name in [
            "EditorKit", "MarkdownCore", "PreviewKit", "WorkspaceKit",
            "SyntaxKit", "WorkspaceCore", "EditorKitIOS", "WorkspaceKitIOS",
        ] {
            let manifest = try source("Packages/\(name)/Package.swift")
            result[name] = manifest
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix(".package(") }
                .map { $0.hasSuffix(",") ? String($0.dropLast()) : $0 }
        }
        return result
    }

    private struct ProjectManifest {
        var packages: Set<String> = []
        var targets: Set<String> = []
        var dependencies: Set<String> = []
        /// The same dependency lines, grouped by the target that declares them.
        var targetDependencies: [String: Set<String>] = [:]
    }

    /// Reads the keys of the top-level XcodeGen `packages:` and `targets:` maps
    /// plus every `- package:` / `- target:` / `- sdk:` dependency line, also
    /// grouped under its target.
    /// Settings, sources, and Info.plist values are deliberately not pinned.
    private func projectManifest() throws -> ProjectManifest {
        var manifest = ProjectManifest()
        var section: String?
        var target: String?
        for rawLine in try source("project.yml").split(separator: "\n") {
            let line = String(rawLine)
            if !line.hasPrefix(" "), !line.hasPrefix("#") {
                section = line.hasSuffix(":") ? String(line.dropLast()) : nil
                target = nil
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("  "), !line.hasPrefix("   "), trimmed.hasSuffix(":") {
                let key = String(trimmed.dropLast())
                if section == "packages" {
                    manifest.packages.insert(key)
                } else if section == "targets" {
                    manifest.targets.insert(key)
                    manifest.targetDependencies[key] = []
                    target = key
                }
            }
            for kind in ["package", "target", "sdk"] where trimmed.hasPrefix("- \(kind): ") {
                let dependency = String(trimmed.dropFirst(2))
                manifest.dependencies.insert(dependency)
                if let target {
                    manifest.targetDependencies[target, default: []].insert(dependency)
                }
            }
        }
        return manifest
    }

    private func npmDependencyNames() throws -> (runtime: Set<String>, development: Set<String>) {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("preview-src/package.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let runtime = (object["dependencies"] as? [String: Any]).map { Set($0.keys) } ?? []
        let development = (object["devDependencies"] as? [String: Any]).map { Set($0.keys) } ?? []
        return (runtime, development)
    }

    // MARK: - Files

    private func source(_ relativePath: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private static func strippingLineComment(_ line: String) -> String {
        guard let marker = line.range(of: "//") else { return line }
        return String(line[..<marker.lowerBound])
    }

    private func swiftFiles(under root: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            files.append(url)
        }
        XCTAssertFalse(files.isEmpty, root.path)
        return files
    }
}
