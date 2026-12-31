import Foundation
import MarkdownCore
import SwiftUI
import WorkspaceCore
import WorkspaceKitIOS

enum IOSWorkspaceSearchReadError: Error, Equatable { case tooLarge, unsupportedEncoding }
enum IOSWorkspaceSearchLimits {
    static let maximumFileBytes = 512 * 1024, maximumMatchesPerFile = 200, maximumMatchesPerQuery = 2000
    static let maximumFiles = 5000, truncationProbeFiles = 8
}

struct IOSWorkspaceSearchOpenDocument: Equatable {
    let workspaceID: IOSWorkspaceIdentity, relativePath: String, text: String
}

struct IOSWorkspaceSearchSession: Sendable {
    let read: @Sendable (IOSFileLocation) async throws -> String, finish: @MainActor () -> Void
}

struct IOSWorkspaceSearchEnvironment {
    var scope: IOSWorkspaceScope?, entries: [IOSWorkspaceEntry], openDocument: IOSWorkspaceSearchOpenDocument?
    var read: @MainActor (IOSFileLocation) async throws -> String
    var beginSession: (@MainActor () throws -> IOSWorkspaceSearchSession)?
}

struct IOSWorkspaceSearchHit: Identifiable, Equatable {
    var id: String; let range: NSRange, line: Int, preview: String, previewMatchRange: NSRange, matchedText: String
}

struct IOSWorkspaceSearchSection: Identifiable {
    let id: String, relativePath: String, location: IOSFileLocation, hits: [IOSWorkspaceSearchHit], truncated: Bool
}

@MainActor final class IOSWorkspaceSearchController: ObservableObject {
    enum Load: Sendable {
        case text(String), tooLarge, unsupportedEncoding, unavailable, failed, folderChanged, cancelled
    }

    struct Pass {
        var produced: [IOSWorkspaceSearchSection] = [], seen: [String: Int] = [:], probesAfterCap = 0, matchCount = 0
        var queryTruncated = false, skippedLarge = 0, skippedEncoding = 0, skippedUnavailable = 0, skippedOther = 0
        var stoppedAfterFileLimit = false, stoppedBeforeRemainingFiles = false, folderChanged = false
    }

    private struct Ctx {
        let tok: UInt64, qry: TextSearchQuery, env: IOSWorkspaceSearchEnvironment, ses: IOSWorkspaceSearchSession?
    }

    private struct Preload { let idx: Int, loc: IOSFileLocation, cached: Load?, isOpen: Bool }
    private struct BatchOut: Sendable {
        let idx: Int, loaded: Load, cacheable: Bool, hits: [IOSWorkspaceSearchHit], truncated: Bool
    }

    @Published private(set) var queryText = ""
    @Published private(set) var caseSensitivity: TextSearchCaseSensitivity = .smart
    @Published private(set) var wholeWord = false
    @Published private(set) var sections: [IOSWorkspaceSearchSection] = []
    @Published var statusText = "Search Markdown files in this folder."
    @Published private(set) var isSearching = false
    var cachedReadCountForTesting: Int {
        readCache.count
    }

    let maximumMatchesPerFile: Int, maximumMatchesPerQuery: Int
    var task: Task<Void, Never>?, generation: UInt64 = 0, readCache = IOSWorkspaceSearchReadCache()
    static let concurrentBatchSize = 6, publishInterval: Duration = .milliseconds(50)

    init(maximumMatchesPerFile: Int = IOSWorkspaceSearchLimits.maximumMatchesPerFile,
         maximumMatchesPerQuery: Int = IOSWorkspaceSearchLimits.maximumMatchesPerQuery)
    {
        self.maximumMatchesPerFile = maximumMatchesPerFile; self.maximumMatchesPerQuery = maximumMatchesPerQuery
    }

    func scheduleSearch(query: String? = nil, caseSensitivity: TextSearchCaseSensitivity? = nil,
                        wholeWord: Bool? = nil, environment env: IOSWorkspaceSearchEnvironment,
                        immediate: Bool = false, reusingReads: Bool = false)
    {
        if !reusingReads { readCache.removeAll() }; if let query { queryText = query }
        if let caseSensitivity { self.caseSensitivity = caseSensitivity }
        if let wholeWord { self.wholeWord = wholeWord }; task?.cancel(); task = nil; generation &+= 1
        let tok = generation
        let tq = TextSearchQuery(pattern: queryText, caseSensitivity: self.caseSensitivity, wholeWord: self.wholeWord)
        if let rej = Self.rejection(tq.pattern, scope: env.scope) {
            sections = []; isSearching = false; statusText = rej; return
        }
        isSearching = true; if sections.isEmpty { statusText = "Searching…" }
        task = Task { [weak self] in
            if !immediate { try? await Task.sleep(nanoseconds: 200_000_000) }
            guard !Task.isCancelled, let self, generation == tok else { return }; await run(tok, tq, env)
        }
    }

    func searchNow(query: String, environment env: IOSWorkspaceSearchEnvironment,
                   caseSensitivity cs: TextSearchCaseSensitivity? = nil, wholeWord ww: Bool = false) async
    {
        scheduleSearch(query: query, caseSensitivity: cs, wholeWord: ww, environment: env, immediate: true)
        await task?.value
    }

    func cancel() {
        task?.cancel(); task = nil; generation &+= 1; readCache.removeAll(); if isSearching { isSearching = false }
    }

    func invalidateCachedRead(_ loc: IOSFileLocation) {
        readCache.remove(loc)
    }
}

extension IOSWorkspaceSearchController {
    private static func rejection(_ pat: String, scope: IOSWorkspaceScope?) -> String? {
        let noDir = "Open a folder to search across files."
        if pat.isEmpty { return scope == .directory ? "Search Markdown files in this folder." : noDir }
        if pat.utf16.count > TextSearchEngine.maximumPatternUTF16Length { return "The search text is too long." }
        if pat.contains(where: \.isNewline) { return "The search text cannot contain a line break." }
        return scope == .directory ? nil : noDir
    }

    private func publish(_ token: UInt64, _ ps: Pass, searching: Bool) {
        guard generation == token, !Task.isCancelled else { return }; sections = ps.produced; isSearching = searching
        if ps.folderChanged { statusText = "The folder changed. Search again."; return }
        let (fc, mc) = (ps.produced.count, ps.matchCount)
        let (mt, ft) = (mc == 1 ? "match" : "matches", fc == 1 ? "file" : "files")
        let base = mc == 0 ? (searching ? "Searching…" : "No matches")
            : (searching ? "Searching… \(mc) \(mt) in \(fc) \(ft) so far" : "\(mc) \(mt) in \(fc) \(ft)")
        let lim = IOSWorkspaceSearchLimits.maximumFiles
        var notes = [ps.queryTruncated ? "Showing the first \(maximumMatchesPerQuery) matches" : nil,
                     ps.stoppedBeforeRemainingFiles ? "Later files were not searched" : nil,
                     ps.stoppedAfterFileLimit ? "Stopped after \(lim) files" : nil].compactMap(\.self)
        for (cnt, one, many) in [(ps.skippedLarge, "is too large", "are too large"),
                                 (ps.skippedEncoding, "is not plain UTF-8", "are not plain UTF-8"),
                                 (ps.skippedUnavailable, "is unavailable", "are unavailable"),
                                 (ps.skippedOther, "could not be read", "could not be read")] where cnt > 0
        {
            notes.append(cnt == 1 ? "1 file \(one)" : "\(cnt) files \(many)")
        }
        statusText = notes.isEmpty ? base : base + ". " + notes.joined(separator: ". ")
    }

    private func run(_ tok: UInt64, _ query: TextSearchQuery, _ env: IOSWorkspaceSearchEnvironment) async {
        let docs = IOSDocumentSceneController.flatten(env.entries)
            .filter { if case .document = $0.kind { true } else { false } }
        let readyAll = docs.filter { if case .available = $0.availability { true } else { false } }
            .sorted { $0.location.relativePath < $1.location.relativePath }
        let unavail = docs.count - readyAll.count - docs.filter { $0.availability == .removed }.count
        let maxF = IOSWorkspaceSearchLimits.maximumFiles, capped = readyAll.count > maxF
        let ready = capped ? Array(readyAll.prefix(maxF)) : readyAll
        var ps = Pass(skippedUnavailable: unavail, stoppedAfterFileLimit: capped), ses: IOSWorkspaceSearchSession?
        if let open = env.openDocument { readCache.remove(open) }
        if let begin = env.beginSession {
            do { ses = try begin() } catch {
                let ws = error as? IOSWorkspaceFailure
                if ws == .grantChanged || ws == .outsideGrant { ps.folderChanged = true }
                publish(tok, ps, searching: false); return
            }
        }
        defer { ses?.finish() }; let ctx = Ctx(tok: tok, qry: query, env: env, ses: ses), iv = Self.publishInterval
        var nextPub = ContinuousClock.now.advanced(by: iv), idx = 0
        while idx < ready.count, !Task.isCancelled, generation == tok {
            let step = (ses != nil && maximumMatchesPerQuery - ps.matchCount > Self.concurrentBatchSize)
                ? Self.concurrentBatchSize : 1
            let end = min(ready.count, idx + step)
            if await !visitSlice(Array(ready[idx ..< end]), ctx, &ps) { break }; idx = end
            let now = ContinuousClock.now
            if now >= nextPub { publish(tok, ps, searching: true); nextPub = now.advanced(by: iv) }
        }
        publish(tok, ps, searching: false)
    }

    private func visitSlice(_ entries: [IOSWorkspaceEntry], _ ctx: Ctx, _ pass: inout Pass) async -> Bool {
        let atCap = pass.matchCount >= maximumMatchesPerQuery
        if atCap, pass.probesAfterCap >= IOSWorkspaceSearchLimits.truncationProbeFiles {
            pass.stoppedBeforeRemainingFiles = true; return false
        }
        let ep = readCache.epoch, perF = atCap ? 1 : maximumMatchesPerFile
        let rem = atCap ? 1 : (maximumMatchesPerQuery - pass.matchCount); var pre: [Preload] = []
        for (off, ent) in entries.enumerated() {
            let loc = ent.location, cached: Load?, isOpen: Bool
            if let op = ctx.env.openDocument, op.workspaceID == loc.workspaceID,
               op.relativePath.utf8.elementsEqual(loc.relativePath.utf8)
            { cached = .text(op.text); isOpen = true } else if let hit = readCache.load(loc) {
                cached = hit; isOpen = false
            } else if ctx.ses == nil {
                let ld: Load
                do { ld = try await .text(ctx.env.read(loc)) } catch { ld = Self.classify(error) }
                cacheIfValid(ld, loc, ctx.tok, ep); cached = ld; isOpen = true
            } else { cached = nil; isOpen = false }
            pre.append(.init(idx: off, loc: loc, cached: cached, isOpen: isOpen))
        }
        let res = await Self.matchBatch(pre, ctx.ses?.read, ctx.qry, perF, rem)
        guard !Task.isCancelled, generation == ctx.tok else { return false }
        for it in res {
            let ent = entries[it.idx]; if it.cacheable { cacheIfValid(it.loaded, ent.location, ctx.tok, ep) }
            if !apply(it.loaded, ent, it.hits, it.truncated, &pass) { return false }
        }
        return !pass.folderChanged && !pass.queryTruncated
    }

    private func cacheIfValid(_ ld: Load, _ loc: IOSFileLocation, _ tok: UInt64, _ ep: UInt64) {
        guard !Task.isCancelled, generation == tok, readCache.epoch == ep else { return }
        switch ld {
        case .text, .tooLarge, .unsupportedEncoding: readCache.store(ld, for: loc)
        default: break
        }
    }

    private func apply(_ ld: Load, _ ent: IOSWorkspaceEntry, _ hits: [IOSWorkspaceSearchHit],
                       _ trunc: Bool, _ ps: inout Pass) -> Bool
    {
        if ps.matchCount >= maximumMatchesPerQuery { return probeCap(ld, !hits.isEmpty, &ps) }
        switch ld {
        case .cancelled: return false
        case .folderChanged: ps.folderChanged = true; return false
        case .tooLarge: ps.skippedLarge += 1
        case .unsupportedEncoding: ps.skippedEncoding += 1
        case .unavailable: ps.skippedUnavailable += 1
        case .failed: ps.skippedOther += 1
        case .text: return recordHits(ent, hits, trunc, &ps)
        }
        return true
    }

    private func probeCap(_ ld: Load, _ hasHits: Bool, _ ps: inout Pass) -> Bool {
        if ps.probesAfterCap >= IOSWorkspaceSearchLimits.truncationProbeFiles {
            ps.stoppedBeforeRemainingFiles = true; return false
        }
        ps.probesAfterCap += 1
        switch ld {
        case .cancelled: return false
        case .folderChanged: ps.folderChanged = true; return false
        case .text where hasHits: ps.queryTruncated = true; return false
        default: return true
        }
    }

    private func recordHits(_ ent: IOSWorkspaceEntry, _ hits: [IOSWorkspaceSearchHit],
                            _ trunc: Bool, _ ps: inout Pass) -> Bool
    {
        let rem = maximumMatchesPerQuery - ps.matchCount, took = Array(hits.prefix(rem))
        if hits.count > rem || (trunc && rem <= maximumMatchesPerFile) { ps.queryTruncated = true }
        ps.matchCount += took.count; guard !took.isEmpty else { return !ps.queryTruncated }
        let path = ent.location.relativePath.isEmpty ? "Untitled" : ent.location.relativePath
        let ord = ps.seen[path, default: 0]; ps.seen[path] = ord + 1; let id = ord == 0 ? path : "\(path)#\(ord)"
        let mapped = took.enumerated().map { idx, hit in
            var copy = hit; copy.id = "\(id)#\(idx)#\(hit.range.location)"; return copy
        }
        ps.produced.append(.init(id: id, relativePath: path, location: ent.location, hits: mapped,
                                 truncated: trunc && ps.matchCount < maximumMatchesPerQuery))
        return !ps.queryTruncated
    }

    private nonisolated static func matchBatch(_ pre: [Preload],
                                               _ read: (@Sendable (IOSFileLocation) async throws -> String)?,
                                               _ query: TextSearchQuery, _ perF: Int, _ rem: Int) async -> [BatchOut]
    {
        await withTaskGroup(of: BatchOut.self) { grp in
            for it in pre {
                grp.addTask(priority: .userInitiated) {
                    let ld: Load
                    if let cached = it.cached { ld = cached } else if let read {
                        do { let tx = try await read(it.loc); ld = Task.isCancelled ? .cancelled : .text(tx) } catch {
                            ld = Self.classify(error)
                        }
                    } else { ld = .unavailable }
                    let cach = it.cached == nil && !it.isOpen, lim = min(max(perF, 0), max(rem, 0))
                    guard case let .text(tx) = ld, !Task.isCancelled, lim > 0 else {
                        let tr = lim <= 0 && rem <= 0
                        return .init(idx: it.idx, loaded: ld, cacheable: cach, hits: [], truncated: tr)
                    }
                    let fd = TextSearchEngine.matches(in: tx, query: query, limit: lim + 1), src = tx as NSString
                    let hits = fd.prefix(lim).enumerated().compactMap { idx, mt -> IOSWorkspaceSearchHit? in
                        guard NSMaxRange(mt.range) <= src.length else { return nil }
                        let sub = src.substring(with: mt.range), id = "\(idx):\(mt.range.location):\(mt.range.length)"
                        return .init(id: id, range: mt.range, line: mt.line, preview: mt.preview,
                                     previewMatchRange: mt.previewMatchRange, matchedText: sub)
                    }
                    return .init(idx: it.idx, loaded: ld, cacheable: cach, hits: hits, truncated: fd.count > lim)
                }
            }
            return await grp.reduce(into: [BatchOut]()) { $0.append($1) }.sorted { $0.idx < $1.idx }
        }
    }

    private nonisolated static func classify(_ err: Error) -> Load {
        if err is CancellationError { return .cancelled }
        if let rd = err as? IOSWorkspaceSearchReadError { return rd == .tooLarge ? .tooLarge : .unsupportedEncoding }
        guard let ws = err as? IOSWorkspaceFailure else { return .failed }
        return switch ws {
        case .tooLarge: .tooLarge
        case .downloading, .offline, .unavailable, .notFound: .unavailable
        case .grantChanged, .outsideGrant: .folderChanged
        default: .failed
        }
    }
}

struct IOSWorkspaceSearchReadCache {
    static let maximumBytes = 32 * 1024 * 1024
    private struct Key: Hashable {
        let workspaceID: IOSWorkspaceIdentity, accessGeneration: UInt64, pathBytes: [UInt8]
        init(_ loc: IOSFileLocation) {
            workspaceID = loc.workspaceID; accessGeneration = loc.accessGeneration
            pathBytes = Array(loc.relativePath.utf8)
        }
    }

    private struct Entry { let load: IOSWorkspaceSearchController.Load, size: Int; var tick: UInt64 }
    private var entries: [Key: Entry] = [:], bytes = 0, tick: UInt64 = 0; private(set) var epoch: UInt64 = 0
    var count: Int {
        entries.count
    }

    mutating func removeAll() {
        entries.removeAll(); bytes = 0; epoch &+= 1
    }

    mutating func load(_ loc: IOSFileLocation) -> IOSWorkspaceSearchController.Load? {
        let ky = Key(loc); guard var ent = entries[ky] else { return nil }
        tick &+= 1; ent.tick = tick; entries[ky] = ent; return ent.load
    }

    mutating func store(_ load: IOSWorkspaceSearchController.Load, for loc: IOSFileLocation) {
        let sz = if case let .text(tx) = load { tx.utf8.count } else { 0 }
        guard sz <= Self.maximumBytes else { return }; let ky = Key(loc)
        if let old = entries.removeValue(forKey: ky) { bytes -= old.size }
        while bytes + sz > Self.maximumBytes,
              let old = entries.min(by: { $0.value.tick < $1.value.tick })?.key,
              let rm = entries.removeValue(forKey: old)
        {
            bytes -= rm.size
        }
        tick &+= 1; entries[ky] = .init(load: load, size: sz, tick: tick); bytes += sz
    }

    mutating func remove(_ open: IOSWorkspaceSearchOpenDocument) {
        let target = Array(open.relativePath.utf8)
        let keys = entries.keys.filter { $0.workspaceID == open.workspaceID && $0.pathBytes == target }
        guard !keys.isEmpty else { return }
        keys.forEach { if let rm = entries.removeValue(forKey: $0) { bytes -= rm.size } }; epoch &+= 1
    }

    mutating func remove(_ loc: IOSFileLocation) {
        if let rm = entries.removeValue(forKey: Key(loc)) { bytes -= rm.size }; epoch &+= 1
    }
}

struct IOSWorkspaceSearchSheet: View {
    @ObservedObject var scene: IOSShellSceneState
    @ObservedObject var search: IOSWorkspaceSearchController
    @FocusState private var queryFocused: Bool

    var body: some View {
        let env = { scene.workspaceSearchEnvironment() }, sr = search
        let opt: (TextSearchCaseSensitivity?, Bool?) -> Void = {
            sr.scheduleSearch(caseSensitivity: $0, wholeWord: $1, environment: env(), immediate: true)
        }
        let prev = { (hit: IOSWorkspaceSearchHit) -> AttributedString in
            guard let rg = Range(hit.previewMatchRange, in: hit.preview) else { return .init(hit.preview) }
            var mt = AttributedString(hit.preview[rg]); mt.inlinePresentationIntent = .stronglyEmphasized
            return AttributedString(hit.preview[..<rg.lowerBound]) + mt + .init(hit.preview[rg.upperBound...])
        }
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                let qB = Binding.ios({ sr.queryText }, { sr.scheduleSearch(query: $0, environment: env()) })
                TextField("Find in folder", text: qB).iosPlainField().submitLabel(.search).focused($queryFocused)
                    .accessibilityLabel("Find in folder").iosID("search.query").onSubmit { opt(nil, nil) }
                iosCasePicker(.ios({ sr.caseSensitivity }, { opt($0, nil) }), "Search case")
                Toggle("Whole Word", isOn: .ios({ sr.wholeWord }, { opt(nil, $0) })).accessibilityLabel("Whole Word")
                Text(sr.statusText).iosMuted(.callout).iosWrap().accessibilityLabel(sr.statusText)
                    .iosID("search.status")
                List(sr.sections) { sec in
                    Section(sec.relativePath) {
                        ForEach(sec.hits) { hit in
                            Button { scene.openWorkspaceSearchHit(hit, in: sec) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Line \(hit.line)").iosMuted()
                                    Text(prev(hit)).font(.body).lineLimit(3).multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }.frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(sec.relativePath), line \(hit.line). \(hit.preview)")
                                .accessibilityHint("Opens the match").accessibilityAddTraits(.isButton)
                        }
                        if sec.truncated { Text("More matches in this file were not shown.").iosMuted() }
                    }
                }.listStyle(.plain).scrollDismissesKeyboard(.interactively)
            }.padding(.horizontal, 16).padding(.top, 12).navigationTitle("Search in Workspace")
                .navigationBarTitleDisplayMode(.inline).iosToolbarDone { scene.dismissPresentation() }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
            .onAppear { queryFocused = true; opt(nil, nil) }
    }
}
