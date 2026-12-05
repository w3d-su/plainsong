import Foundation
import SwiftParser
import SwiftSyntax

final class BoundaryVisitor: SyntaxVisitor {
    private let target: String
    private let location: SourceLocationConverter
    var diagnostics: [String] = []

    init(path: String, source: SourceFileSyntax) {
        let parts = path.split(separator: "/")
        if contractSources.contains(path) {
            target = "PreviewKitContracts"
        } else {
            target = parts.count > 3 && parts[0] == "Packages" ? String(parts[3]) : ""
        }
        location = SourceLocationConverter(fileName: path, tree: source)
        super.init(viewMode: .sourceAccurate)
    }

    private func report(_ node: some SyntaxProtocol, _ message: String) {
        let start = node.startLocation(converter: location)
        diagnostics.append("\(start.file):\(start.line):\(start.column): error: \(message)")
    }

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        let portable = ["MarkdownCore", "WorkspaceCore", "SyntaxKit", "PreviewKitContracts"]
        let platform = ["AppKit", "UIKit", "WebKit", "SwiftUI", "STTextView"]
        let adapters = [
            "EditorKit",
            "EditorKitIOS",
            "PreviewKit",
            "WorkspaceKit",
            "WorkspaceKitIOS",
            "Plainsong",
            "PlainsongIOS",
        ]
        if let module = node.path.first?.name.text {
            let sibling = portable.contains(module) && module != "MarkdownCore" && module != target
            if portable.contains(target), platform.contains(module) || adapters.contains(module) || sibling {
                report(node, "\(target) imports \(module)")
            }
            if target == "WorkspaceCore", ["Darwin", "CoreServices"].contains(module) {
                report(node, "filesystem authority belongs in a workspace adapter")
            }
        }
        return .skipChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let callee = node.calledExpression.as(MemberAccessExprSyntax.self),
           callee.declName.baseName.text == "global",
           callee.base?.lastToken(viewMode: .sourceAccurate)?.text == "DispatchQueue"
        {
            report(node, "use structured concurrency for background work")
        }
        return .visitChildren
    }
}

let contractSources = Set((ProcessInfo.processInfo.environment["PLAINSONG_CONTRACT_SOURCES"] ?? "")
    .split(separator: "\n").map(String.init))
var failed = false
for path in CommandLine.arguments.dropFirst() {
    let tree = try Parser.parse(source: String(contentsOfFile: path, encoding: .utf8))
    let visitor = BoundaryVisitor(path: path, source: tree)
    visitor.walk(tree)
    for diagnostic in visitor.diagnostics {
        print(diagnostic)
        failed = true
    }
}

exit(failed ? 1 : 0)
