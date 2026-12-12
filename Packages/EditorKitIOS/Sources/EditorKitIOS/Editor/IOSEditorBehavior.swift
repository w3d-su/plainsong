import MarkdownCore

extension MarkdownEditCommand {
    var undoActionName: String {
        switch self {
        case .insertNewline:
            "New Line"
        case let .insertTab(backwards):
            backwards ? "Outdent" : "Indent"
        case .type:
            "Typing"
        case .toggleCheckbox:
            "Checkbox"
        case .formatTable:
            "Format Table"
        case .format:
            "Format"
        }
    }
}
