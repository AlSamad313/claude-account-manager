import Foundation

public struct SessionRow: Equatable, Sendable {
    public var profileId: String
    public var sessionId: String
    public var cwd: String?
    public var title: String
    public var lastActivity: Date
    public var live: Bool
    public var status: String?
    public var entrypoint: String?
    public var pid: Int32?
    public var procStart: Date?
    public var mayBeStale: Bool
    /// The model and effort of the newest reply read, if any.
    public var setting: ModelSetting? = nil
    /// API-equivalent cost, as Claude Code last saved it.
    public var cost: SessionCost? = nil
    /// Claude Code's newest recap of the session, if it wrote one.
    public var recap: String? = nil
    /// The title is a real name, not "Untitled".
    public var hasName: Bool = false
    /// The name comes from Claude Code or from /rename, rather than from this app.
    public var hasOwnName: Bool = false
    /// False when Claude Code saved no transcript, so it can't be resumed; a new chat opens in its folder.
    public var saved: Bool = true
    /// How it ended, from the ledger, when it was started in a terminal.
    public var outcome: LedgerOutcome? = nil
}

public struct SessionIndexResult: Equatable, Sendable {
    public var rows: [SessionRow]
    public var parseFailures: Int
}

/// Merged session list. For display only: safety checks use LiveSessionReader, never this,
/// because this hides desktop app sessions.
public final class SessionIndex {
    /// Hidden from the list. The Cowork value is added once S0 check 16 finds it. An unknown value is shown.
    public static let hiddenEntrypoints: Set<String> = ["claude-desktop"]

    public let locator: ConfigLocator
    public let live: LiveSessionReader
    public let ledger: SessionLedger
    /// Names this app gave to chats Claude Code left untitled. Read on each listing.
    public var generatedNames: () -> [String: String]
    private var cache: [String: (size: Int, modified: Date, summary: TranscriptSummary?)] = [:]

    public init(locator: ConfigLocator, processes: ProcessInfoProviding = ProcessInfoProvider()) {
        self.locator = locator
        self.live = LiveSessionReader(locator: locator, processes: processes)
        self.ledger = SessionLedger(locator: locator, processes: processes)
        let names = SessionNameStore(locator: locator)
        self.generatedNames = { names.names() }
    }

    public func sessions(for profiles: [Profile]) -> SessionIndexResult {
        var rows: [SessionRow] = []
        var failures = 0
        // Newest first, so the first entry for a chat is how it last ended.
        let entries = ledger.entries()
        for p in profiles {
            let (summaries, failed) = transcripts(of: p)
            let generated = generatedNames()
            failures += failed
            var byId = Dictionary(summaries.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, b in a.lastActivity > b.lastActivity ? a : b })
            // A live record with no transcript yet still gives a row. If a session has several
            // live records, the newest process wins.
            let liveRecords = live.liveRecords(for: p).sorted { ($0.procStart ?? .distantPast) < ($1.procStart ?? .distantPast) }
            var recordById: [String: LiveRecord] = [:]
            for r in liveRecords { recordById[r.sessionId] = r }
            for (id, rec) in recordById {
                let t = byId.removeValue(forKey: id)
                rows.append(row(p, id: id, summary: t, record: rec, generated: generated[id]))
            }
            for (id, t) in byId { rows.append(row(p, id: id, summary: t, record: nil, generated: generated[id])) }
            // A chat Claude Code never saved would otherwise vanish when it ends.
            let listed = Set(rows.map(\.sessionId))
            var seen = Set<String>()
            for e in entries where e.profileId == p.id && e.outcome != .running {
                guard let id = e.sessionId, !listed.contains(id), seen.insert(id).inserted else { continue }
                var r = row(p, id: id, summary: nil, record: nil, generated: generated[id])
                r.cwd = e.cwd
                if !r.hasName, let cwd = e.cwd, cwd != locator.home.path, cwd != "/" { r.title = (cwd as NSString).lastPathComponent }
                r.lastActivity = e.ended ?? e.started
                r.saved = false
                rows.append(r)
            }
        }
        var outcomes: [String: LedgerOutcome] = [:]
        for e in entries.reversed() { if let id = e.sessionId { outcomes[id] = e.outcome } }
        for i in rows.indices where !rows[i].live { rows[i].outcome = outcomes[rows[i].sessionId] }
        let shown = rows.filter { row in
            guard let e = row.entrypoint else { return true }
            return !Self.hiddenEntrypoints.contains(e)
        }
        return SessionIndexResult(rows: shown.sorted(by: Self.order), parseFailures: failures)
    }

    public func ownerOf(sessionId: String, in profiles: [Profile]) -> Profile? {
        for p in profiles {
            if transcriptURL(sessionId: sessionId, profile: p) != nil { return p }
            if live.liveRecords(for: p).contains(where: { $0.sessionId == sessionId }) { return p }
        }
        return nil
    }

    public func transcriptURL(sessionId: String, profile p: Profile) -> URL? {
        let fm = FileManager.default
        let root = locator.configDir(for: p).appendingPathComponent("projects")
        for project in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let url = root.appendingPathComponent(project).appendingPathComponent(sessionId + ".jsonl")
            if fm.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private static func order(_ a: SessionRow, _ b: SessionRow) -> Bool {
        if a.live != b.live { return a.live }
        if a.lastActivity != b.lastActivity { return a.lastActivity > b.lastActivity }
        return a.sessionId < b.sessionId
    }

    private func row(_ p: Profile, id: String, summary t: TranscriptSummary?, record r: LiveRecord?, generated: String?) -> SessionRow {
        let own = r?.name.flatMap { $0.isEmpty ? nil : $0 } ?? t?.title
        let cwd = r?.cwd ?? t?.cwd
        // Until a chat has a name, its project folder says more than "Untitled".
        let folder = cwd.flatMap { $0 == locator.home.path || $0 == "/" ? nil : ($0 as NSString).lastPathComponent }
        var row = SessionRow(profileId: p.id, sessionId: id, cwd: cwd, title: own ?? generated ?? folder ?? "Untitled",
                          lastActivity: t?.lastActivity ?? Date(), live: r != nil, status: r?.status,
                          entrypoint: r?.entrypoint ?? t?.entrypoint, pid: r?.pid, procStart: r?.procStart,
                          mayBeStale: r != nil && r?.procStart == nil, setting: t?.setting, cost: t?.cost, recap: t?.recap)
        row.hasName = own != nil || generated != nil
        row.hasOwnName = own != nil
        return row
    }

    private func transcripts(of p: Profile) -> ([TranscriptSummary], Int) {
        let fm = FileManager.default
        let root = locator.configDir(for: p).appendingPathComponent("projects")
        var out: [TranscriptSummary] = []
        var failed = 0
        var toRead: [(url: URL, size: Int, modified: Date)] = []
        for project in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let dir = root.appendingPathComponent(project)
            for file in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where file.hasSuffix(".jsonl") {
                let url = dir.appendingPathComponent(file)
                var st = stat()
                guard stat(url.path, &st) == 0 else {
                    failed += 1
                    continue
                }
                let size = Int(st.st_size)
                let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                if let c = cache[url.path], c.size == size, c.modified == modified {
                    if let summary = c.summary { out.append(summary) } else { failed += 1 }
                } else {
                    toRead.append((url, size, modified))
                }
            }
        }
        var read = [TranscriptSummary?](repeating: nil, count: toRead.count)
        read.withUnsafeMutableBufferPointer { buffer in
            let slots = UncheckedBox(buffer)
            DispatchQueue.concurrentPerform(iterations: toRead.count) { i in
                slots.value[i] = TranscriptReader.summary(of: toRead[i].url, size: toRead[i].size, modified: toRead[i].modified)
            }
        }
        for (i, item) in toRead.enumerated() {
            cache[item.url.path] = (item.size, item.modified, read[i])
            if let summary = read[i] { out.append(summary) } else { failed += 1 }
        }
        return (out, failed)
    }
}

/// Each concurrent iteration writes only its own slot.
private struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
