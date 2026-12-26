import AppKit
import ApplicationServices

/// Walks the hosted window's accessibility tree so layout tests can find and drive
/// SwiftUI controls the way VoiceOver does.
@MainActor
enum AccessibilityQuery {
    static func find(identifier: String?, label: String?, in window: NSWindow) -> AXUIElement? {
        var seen = Set<CFHashCode>()
        for root in roots(for: window) {
            if let found = search(root, identifier: identifier, label: label, seen: &seen, depth: 0) {
                return found
            }
        }
        return nil
    }

    static func summary(in window: NSWindow) -> String {
        var seen = Set<CFHashCode>()
        var lines: [String] = []
        for root in roots(for: window) {
            collect(root, seen: &seen, lines: &lines, depth: 0)
        }
        return "AX elements (\(lines.count)):\n" + lines.joined(separator: "\n")
    }

    static func value(of element: AXUIElement) -> String? {
        attribute(element, kAXValueAttribute) as? String
    }

    /// The text an element shows: its value, or its label where the system puts it there.
    static func text(of element: AXUIElement) -> String? {
        [kAXValueAttribute, kAXDescriptionAttribute]
            .compactMap { attribute(element, $0) as? String }
            .first { !$0.isEmpty }
    }

    static func role(of element: AXUIElement) -> String? {
        attribute(element, kAXRoleAttribute) as? String
    }

    static func numericValue(of element: AXUIElement) -> Double? {
        (attribute(element, kAXValueAttribute) as? NSNumber)?.doubleValue
    }

    static func valueDescription(of element: AXUIElement) -> String? {
        attribute(element, kAXValueDescriptionAttribute) as? String
    }

    static func minValue(of element: AXUIElement) -> Double? {
        (attribute(element, kAXMinValueAttribute) as? NSNumber)?.doubleValue
    }

    static func maxValue(of element: AXUIElement) -> Double? {
        (attribute(element, kAXMaxValueAttribute) as? NSNumber)?.doubleValue
    }

    static func performPress(on element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    static func performIncrement(on element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXIncrementAction as CFString) == .success
    }

    /// Like `find`, but searches only the accessibility window at `window`'s frame, so two
    /// windows that share identifiers and titles cannot answer for each other.
    static func find(identifier: String?, label: String?, onlyIn window: NSWindow) -> AXUIElement? {
        guard let root = accessibilityWindow(at: window.frame) else { return nil }
        var seen = Set<CFHashCode>()
        return search(root, identifier: identifier, label: label, seen: &seen, depth: 0)
    }

    private static func accessibilityWindow(at frame: NSRect) -> AXUIElement? {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        // Accessibility positions are top-left based, from the top of the primary screen.
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let expected = CGPoint(x: frame.minX, y: primaryTop - frame.maxY)
        return children(of: app, attribute: kAXWindowsAttribute).first { candidate in
            guard let raw = attribute(candidate, kAXPositionAttribute),
                  CFGetTypeID(raw) == AXValueGetTypeID()
            else {
                return false
            }
            var point = CGPoint.zero
            guard AXValueGetValue(unsafeBitCast(raw, to: AXValue.self), .cgPoint, &point) else { return false }
            return abs(point.x - expected.x) < 2 && abs(point.y - expected.y) < 2
        }
    }

    private static func roots(for window: NSWindow) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let windows = children(of: app, attribute: kAXWindowsAttribute)
        let title = window.title
        let titled = windows.filter { attribute($0, kAXTitleAttribute) as? String == title }
        var ordered = titled.isEmpty ? windows : titled
        if let focused = element(attribute(app, kAXFocusedWindowAttribute)) {
            ordered.insert(focused, at: 0)
        }
        return ordered
    }

    private static func search(
        _ element: AXUIElement, identifier: String?, label: String?, seen: inout Set<CFHashCode>, depth: Int
    ) -> AXUIElement? {
        guard depth < 30, seen.insert(CFHash(element)).inserted else { return nil }
        let identifierMatches = identifier == nil || attribute(element, kAXIdentifierAttribute) as? String == identifier
        // A button that AppKit draws may keep its text in the title.
        let labelMatches = label == nil || [kAXDescriptionAttribute, kAXTitleAttribute].contains {
            attribute(element, $0) as? String == label
        }
        if identifierMatches, labelMatches, identifier != nil || label != nil { return element }
        for child in children(of: element, attribute: kAXChildrenAttribute) {
            if let found = search(child, identifier: identifier, label: label, seen: &seen, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func collect(_ element: AXUIElement, seen: inout Set<CFHashCode>, lines: inout [String],
                                depth: Int)
    {
        guard depth < 30, lines.count < 40, seen.insert(CFHash(element)).inserted else { return }
        let role = attribute(element, kAXRoleAttribute) as? String
        let identifier = attribute(element, kAXIdentifierAttribute) as? String
        let label = attribute(element, kAXDescriptionAttribute) as? String
        if role != nil || identifier != nil || label != nil {
            let text = value(of: element) ?? "-"
            lines.append("role=\(role ?? "-") id=\(identifier ?? "-") label=\(label ?? "-") value=\(text)")
        }
        for child in children(of: element, attribute: kAXChildrenAttribute) {
            collect(child, seen: &seen, lines: &lines, depth: depth + 1)
        }
    }

    private static func children(of element: AXUIElement, attribute name: String) -> [AXUIElement] {
        guard let raw = attribute(element, name) else { return [] }
        guard CFGetTypeID(raw) == CFArrayGetTypeID() else { return self.element(raw).map { [$0] } ?? [] }
        let array = unsafeBitCast(raw, to: CFArray.self)
        return (0 ..< CFArrayGetCount(array)).compactMap { index in
            let pointer = CFArrayGetValueAtIndex(array, index)
            guard let pointer else { return nil }
            let value = Unmanaged<CFTypeRef>.fromOpaque(pointer).takeUnretainedValue()
            return self.element(value)
        }
    }

    /// `as? AXUIElement` always succeeds for any CF value, so the type id selects real elements.
    private static func element(_ raw: CFTypeRef?) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success else { return nil }
        return raw
    }
}
