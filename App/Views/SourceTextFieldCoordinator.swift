import AppKit
import MarkdownCore
import SwiftUI

@MainActor
class SourceTextFieldCoordinator: NSObject, NSTextFieldDelegate {
    var text: Binding<String>

    init(text: Binding<String>) {
        self.text = text
    }

    func applyExternalText(_ value: String, to field: NSTextField) {
        guard !hasMarkedText(field), !ExactSourceText.matches(field.stringValue, value) else { return }
        field.stringValue = value
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, !hasMarkedText(field) else { return }
        publish(field.stringValue)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        publish(field.stringValue)
    }

    private func hasMarkedText(_ field: NSTextField) -> Bool {
        (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    private func publish(_ value: String) {
        guard !ExactSourceText.matches(text.wrappedValue, value) else { return }
        text.wrappedValue = value
    }
}
