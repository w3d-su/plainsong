import AppKit
@testable import EditorKit
import MarkdownCore
import STTextView
import XCTest

/// Answers the Format ▸ Line Breaks sheet without presenting it, and records what it was asked.
@MainActor
final class RecordingLineBreakConversionPresenter: EditorLineBreakConversionPresenting {
    enum Answer {
        case convert
        case cancel
        /// Keeps the sheet "open" until the test calls `answer(_:)`.
        case hold
    }

    var answerMode: Answer
    private(set) var summaries: [EditorLineBreakConversionSummary] = []
    private(set) var windows: [NSWindow?] = []
    private var pending: (@MainActor (Bool) -> Void)?

    init(_ answer: Answer) {
        answerMode = answer
    }

    func present(
        _ summary: EditorLineBreakConversionSummary,
        in window: NSWindow?,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        summaries.append(summary)
        windows.append(window)
        switch answerMode {
        case .convert:
            completion(true)
        case .cancel:
            completion(false)
        case .hold:
            pending = completion
        }
    }

    func answer(_ confirmed: Bool) {
        let completion = pending
        pending = nil
        completion?(confirmed)
    }
}

@MainActor
final class LineBreakConversionOutcomeBox {
    var outcomes: [EditorLineBreakConversionOutcome] = []

    var last: EditorLineBreakConversionOutcome? {
        outcomes.last
    }
}

@MainActor
final class NativeTextChangeCounter {
    private(set) var count = 0
    private var observer: NSObjectProtocol?

    init(_ textView: STTextView) {
        observer = NotificationCenter.default.addObserver(
            forName: STTextView.textDidChangeNotification,
            object: textView,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.count += 1
            }
        }
    }

    func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        observer = nil
    }
}

@MainActor
enum EditorLineBreakConversionTestSupport {
    @discardableResult
    static func convert(
        _ operation: LineBreakConversionOperation,
        in fixture: EditorReplaceBatchSpikeSupport.Fixture,
        presenter: RecordingLineBreakConversionPresenter,
        outcomes: LineBreakConversionOutcomeBox = LineBreakConversionOutcomeBox()
    ) -> LineBreakConversionOutcomeBox {
        fixture.coordinator.lineBreakConversionPresenter = presenter
        fixture.coordinator.performLineBreakConversion(operation, in: fixture.textView) { outcome in
            outcomes.outcomes.append(outcome)
        }
        return outcomes
    }

    static func viewText(_ fixture: EditorReplaceBatchSpikeSupport.Fixture) -> String {
        EditorReplaceBatchSpikeSupport.viewText(in: fixture.textView)
    }

    static func convertedCount(_ outcome: EditorLineBreakConversionOutcome?) -> Int? {
        guard case let .converted(conversion) = outcome else { return nil }
        return conversion.convertedLineBreakCount
    }
}
