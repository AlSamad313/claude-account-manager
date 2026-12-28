import Foundation

/// How a chat in the ledger ended.
public enum LedgerOutcome: String, Equatable, Sendable {
    case running
    /// Claude Code exited normally, for example with /exit.
    case ended
    /// Stopped on purpose: Ctrl-C, or Stop in this app.
    case stopped
    /// Its Terminal window or tab was closed.
    case closed
    /// Claude Code crashed or was killed.
    case crashed
    /// It failed within seconds of starting, so reopening it would fail again.
    case failed
    /// It never got to write its end: the Mac crashed or lost power, or a shutdown cut it off.
    case interrupted

    /// Ends the app reopens by itself.
    public var needsRestore: Bool { self == .crashed || self == .interrupted }
}

public struct LedgerEntry: Equatable, Sendable {
    /// The file name without ".json". Unique per launch.
    public var key: String
    public var pid: Int32
    public var profileId: String
    /// Nil when Claude Code chose the ID, for example after `claude --model x`.
    public var sessionId: String?
    public var cwd: String?
    public var started: Date
    public var ended: Date?
    public var exitCode: Int?
    public var outcome: LedgerOutcome
    /// The app has already reopened it, or chose not to.
    public var handled: Bool
}

/// Reads the wrapper's ledger in ~/.claude-profiles/run/ledger: one hidden file per chat started in
/// a terminal, kept after it ends. The app writes only `.handled` markers and the power-off time.
public struct SessionLedger {
    public let locator: ConfigLocator
    public let processes: ProcessInfoProviding
    /// A chat that failed faster than this is not reopened, because it would fail again.
    public var minimumRun: TimeInterval = 30
    /// Ledger files are deleted after this long.
    public var keep: TimeInterval = 7 * 24 * 3600

    public init(locator: ConfigLocator, processes: ProcessInfoProviding = ProcessInfoProvider()) {
        self.locator = locator
        self.processes = processes
    }

    public var dir: URL { locator.profilesRoot.appendingPathComponent("run/ledger") }
    public var powerOffFile: URL { locator.profilesRoot.appendingPathComponent("run/power-off") }

    /// Newest first.
    public func entries() -> [LedgerEntry] {
        let fm = FileManager.default
        let names = Set((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
        let powerOff = lastPowerOff()
        return names.filter { $0.hasSuffix(".json") }.compactMap { name -> LedgerEntry? in
            let key = String(name.dropLast(5))
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)),
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            return Self.entry(key: key, o, handled: names.contains(key + ".handled"), powerOff: powerOff,
                              minimumRun: minimumRun, processes: processes)
        }
        .sorted { $0.started != $1.started ? $0.started > $1.started : $0.key > $1.key }
    }

    static func entry(key: String, _ o: [String: Any], handled: Bool, powerOff: Date?, minimumRun: TimeInterval,
                      processes: ProcessInfoProviding) -> LedgerEntry? {
        guard let pid = (o["pid"] as? NSNumber)?.int32Value, let profileId = o["profileId"] as? String,
              let startedAt = (o["started"] as? NSNumber)?.doubleValue else { return nil }
        let started = Date(timeIntervalSince1970: startedAt)
        let sid = (o["sessionId"] as? String).flatMap { UUID(uuidString: $0) != nil ? $0.lowercased() : nil }
        var e = LedgerEntry(key: key, pid: pid, profileId: profileId, sessionId: sid, cwd: o["cwd"] as? String,
                            started: started, ended: nil, exitCode: nil, outcome: .running, handled: handled)
        guard o["state"] as? String == "ended" else {
            e.outcome = LiveSessionReader.verified(pid: pid, startedAround: startedAt, processes) != nil ? .running : .interrupted
            return e
        }
        let ended = (o["ended"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) } ?? started
        let code = (o["exitCode"] as? NSNumber)?.intValue ?? 0
        let hangup = (o["hangup"] as? NSNumber)?.intValue == 1
        let terminated = (o["terminated"] as? NSNumber)?.intValue == 1
        e.ended = ended
        e.exitCode = code
        e.outcome = classify(code: code, hangup: hangup, terminated: terminated, ran: ended.timeIntervalSince(started),
                             cutByPowerOff: powerOff.map { ended.timeIntervalSince($0) > -30 && ended.timeIntervalSince($0) < 300 } ?? false,
                             minimumRun: minimumRun)
        return e
    }

    static func classify(code: Int, hangup: Bool, terminated: Bool, ran: TimeInterval, cutByPowerOff: Bool,
                         minimumRun: TimeInterval) -> LedgerOutcome {
        // A shutdown or restart closes every window, which looks like a closed window.
        if hangup || terminated || code == 129 { return cutByPowerOff ? .interrupted : (terminated ? .stopped : .closed) }
        if code == 0 { return .ended }
        if code == 130 || code == 143 { return .stopped }
        if code > 128 { return .crashed }
        return ran >= minimumRun ? .crashed : .failed
    }

    /// Chats to reopen: cut off within `maxAge`, not reopened yet, and not running or reopened since.
    public func pending(now: Date = Date(), maxAge: TimeInterval = 24 * 3600, liveSessionIds: Set<String>) -> [LedgerEntry] {
        let all = entries()
        return all.filter { e in
            guard e.outcome.needsRestore, !e.handled, now.timeIntervalSince(e.ended ?? e.started) < maxAge else { return false }
            guard let sid = e.sessionId else { return true }
            if liveSessionIds.contains(sid) { return false }
            return !all.contains { $0.sessionId == sid && $0.started > e.started }
        }
    }

    /// How many times this chat was reopened automatically within `window`.
    public func restoreCount(sessionId: String, within window: TimeInterval, now: Date = Date()) -> Int {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { name in
            guard name.hasSuffix(".handled") else { return false }
            let url = dir.appendingPathComponent(name)
            guard let m = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  now.timeIntervalSince(m) < window else { return false }
            return (try? String(contentsOf: url, encoding: .utf8)) == "restored " + sessionId
        }.count
    }

    /// `note` says what was done, such as "restored <id>" or "skipped".
    public func markHandled(_ e: LedgerEntry, note: String) {
        try? AtomicFile.write(Data(note.utf8), to: dir.appendingPathComponent(e.key + ".handled"), mode: 0o600)
    }

    /// Called when macOS is about to shut down or restart.
    public func notePowerOff(_ date: Date = Date()) {
        try? FileManager.default.createDirectory(at: powerOffFile.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? AtomicFile.write(Data(String(Int(date.timeIntervalSince1970)).utf8), to: powerOffFile, mode: 0o600)
    }

    func lastPowerOff() -> Date? {
        guard let s = try? String(contentsOf: powerOffFile, encoding: .utf8), let t = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return Date(timeIntervalSince1970: t)
    }

    /// Deletes ledger files older than `keep`, and their markers. Running chats are kept.
    public func prune(now: Date = Date()) {
        let fm = FileManager.default
        let running = Set(entries().filter { $0.outcome == .running }.map { $0.key + ".json" })
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !running.contains(name) {
            let url = dir.appendingPathComponent(name)
            guard let m = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, now.timeIntervalSince(m) > keep else { continue }
            try? fm.removeItem(at: url)
        }
    }
}
