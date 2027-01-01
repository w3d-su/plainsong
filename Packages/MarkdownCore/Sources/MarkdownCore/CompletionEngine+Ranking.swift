import Foundation

struct CompletionRanking {
    private static let limit = 50
    private let query: String
    private let range: NSRange
    private var boosts: [String: Int] = [:]
    private var best: [(score: Int, completion: Completion)] = []

    init(context: CompletionContext, recentIDs: [String]) {
        query = Self.normalized(context.query)
        range = context.replacementRange
        for (rank, id) in recentIDs.prefix(250).enumerated() where boosts[id] == nil {
            boosts[id] = 250 - rank
        }
    }

    var results: [Completion] {
        Task.isCancelled ? [] : best.map(\.completion)
    }

    func languages(keeping identifier: String) -> [Completion] {
        guard !identifier.isEmpty else { return results }
        let alternatives = results.filter { $0.label.caseInsensitiveCompare(identifier) != .orderedSame }
        guard !alternatives.isEmpty else { return [] }
        let typed = Completion(label: identifier, insertText: identifier, kind: .language, replacementRange: range)
        return [typed] + alternatives.prefix(Self.limit - 1)
    }

    /// Snippets are never filtered: a typed marker and recent use only move them up.
    func keepingAll(_ items: [Completion], preferringPrefix query: String) -> [Completion] {
        func score(_ item: Completion) -> Int {
            let prefixed = !query.isEmpty && item.insertText.hasPrefix(query)
            return (prefixed ? 1000 : 0) + (boosts[item.id] ?? 0)
        }
        let scored: [(order: Int, score: Int)] = items.enumerated().map { ($0.offset, score($0.element)) }
        let ordered = scored.sorted { $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score }
        return ordered.map { items[$0.order] }
    }

    mutating func add(_ values: [String], kind: Completion.Kind, dotSlash: Bool = false) {
        for (index, value) in values.enumerated() {
            if index.isMultiple(of: 64), Task.isCancelled { return }
            offer(value) { range in
                let label = dotSlash ? "./" + value : value
                let insertion = kind == .frontmatterKey ? value + ": " : label
                return Completion(id: dotSlash ? "\(kind.rawValue):\(value)" : nil, label: label,
                                  insertText: insertion, kind: kind, replacementRange: range)
            }
        }
    }

    mutating func offer(_ value: String, makeCompletion: (NSRange) -> Completion) {
        var score = 0
        if !query.isEmpty {
            let match = Self.normalized(value)
            let prefix = match.hasPrefix(query)
            guard prefix || fuzzyMatches(match) else { return }
            score = prefix ? 1000 : 0
        }

        let completion = makeCompletion(range)
        score += boosts[completion.id] ?? 0
        func precedes(_ entry: (score: Int, completion: Completion)) -> Bool {
            if score != entry.score { return score > entry.score }
            let label = entry.completion.label
            return completion.label != label && completion.label.localizedStandardCompare(label) == .orderedAscending
        }

        if best.count == Self.limit, let last = best.last {
            guard precedes(last) else { return }
            best.removeLast()
        }
        var lower = 0
        var upper = best.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if precedes(best[middle]) {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        best.insert((score, completion), at: lower)
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func fuzzyMatches(_ candidate: String) -> Bool {
        var remaining = candidate[...]
        for character in query {
            guard let match = remaining.firstIndex(of: character) else { return false }
            remaining = remaining[match...].dropFirst()
        }
        return true
    }
}
