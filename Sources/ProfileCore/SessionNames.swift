import Foundation

/// Makes text safe to show as a name or a window title: no control or formatting characters,
/// which could otherwise act as terminal escape sequences, one line, and a set length.
public enum TitleText {
    public static func clean(_ text: String, max: Int = 60) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                out.append(" ")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        var s = out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let quotes: Set<Character> = ["\"", "'", "`", "“", "”", "‘", "’"]
        while let f = s.first, quotes.contains(f) { s.removeFirst() }
        while let l = s.last, quotes.contains(l) || l == "." { s.removeLast() }
        s = s.trimmingCharacters(in: .whitespaces)
        guard s.count > max else { return s }
        let cut = s.prefix(max - 1)
        let word = cut.lastIndex(of: " ").map { String(cut[..<$0]) } ?? String(cut)
        return word.trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Names the app gave to chats that Claude Code left untitled. Kept in the app's own folder,
/// never in Claude Code's files.
public struct SessionNameStore {
    public struct Entry: Codable, Equatable, Sendable {
        /// nil when the chat was too short to name, or naming failed.
        public var name: String?
        /// The transcript's size when this was tried, so a grown chat can be named again.
        public var size: Int
        public var at: Date
        public var failed: Bool
    }

    public let file: URL

    public init(locator: ConfigLocator) {
        file = locator.profilesRoot.appendingPathComponent("session-names.json")
    }

    public func load() -> [String: Entry] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode([String: Entry].self, from: data)) ?? [:]
    }

    public func save(_ entries: [String: Entry]) throws {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AtomicFile.write(try e.encode(entries), to: file, mode: 0o600)
    }

    public func names() -> [String: String] {
        load().compactMapValues(\.name)
    }
}

/// Asks Claude for a short name, on the chat's own account, with Haiku. It runs with no tools, no
/// MCP servers and no settings files, so the user's hooks and plugins don't run, and it isn't saved
/// as a session.
public struct SessionNamer {
    public static let systemPrompt = "You name coding sessions. Reply with only a title of 3 to 6 words, in sentence case, saying what was worked on. No quotes, no trailing full stop."

    public let cli: ClaudeCLI

    public init(cli: ClaudeCLI) { self.cli = cli }

    public static let arguments = ["-p", "--model", "haiku", "--no-session-persistence", "--tools", "", "--strict-mcp-config",
                                   "--setting-sources", "", "--system-prompt", systemPrompt, "--output-format", "json"]

    public func name(excerpt: String, profile: Profile) -> String? {
        let r = cli.run(Self.arguments, profile: profile, timeout: 60, input: Data(excerpt.utf8))
        guard r.exitCode == 0, let obj = (try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8))) as? [String: Any],
              obj["is_error"] as? Bool != true, let text = obj["result"] as? String else { return nil }
        let name = TitleText.clean(text.components(separatedBy: .newlines).first ?? "")
        guard name.count >= 3, !SecretDetector.looksSecret(name) else { return nil }
        return name
    }

    /// What Claude sees: the folder, the first and latest requests, the files changed and Claude
    /// Code's recap, all cut short. Never tool output.
    public static func excerpt(details d: ModelHistory, folder: String?) -> String {
        var parts = ["Session excerpt:"]
        if let folder { parts.append("Folder: " + (folder as NSString).lastPathComponent) }
        let first = d.openingPrompts.map { "- " + String($0.prefix(400)) }
        if !first.isEmpty { parts.append("Opening requests:\n" + first.joined(separator: "\n")) }
        let recent = d.recentPrompts.filter { !d.openingPrompts.contains($0) }.map { "- " + String($0.prefix(400)) }
        if !recent.isEmpty { parts.append("Latest requests:\n" + recent.joined(separator: "\n")) }
        if !d.changedFiles.isEmpty { parts.append("Files changed: " + d.changedFiles.prefix(15).joined(separator: ", ")) }
        if let recap = d.recap { parts.append("Recap: " + String(recap.prefix(600))) }
        return String(parts.joined(separator: "\n").prefix(4000))
    }
}

/// Picks untitled chats and names them, one at a time and a limited number per hour. The app
/// calls it only from one serial queue, which is why it can be sent there.
public final class SessionNaming: @unchecked Sendable {
    public static let minimumReplies = 3
    public static let perHour = 20

    public let store: SessionNameStore
    let index: SessionIndex
    let namer: SessionNamer
    public var now: () -> Date = Date.init
    private var recent: [Date] = []

    public init(locator: ConfigLocator, cli: ClaudeCLI) {
        store = SessionNameStore(locator: locator)
        index = SessionIndex(locator: locator)
        namer = SessionNamer(cli: cli)
    }

    init(store: SessionNameStore, index: SessionIndex, namer: SessionNamer) {
        self.store = store
        self.index = index
        self.namer = namer
    }

    /// Names at most one chat. Returns true when it saved a new name.
    @discardableResult
    public func nameNext(rows: [SessionRow], profiles: [Profile]) -> Bool {
        let t = now()
        recent = recent.filter { t.timeIntervalSince($0) < 3600 }
        guard recent.count < Self.perHour else { return false }
        var entries = store.load()
        let candidates = rows.filter { !$0.hasOwnName }.sorted { ($0.live ? 1 : 0, $0.lastActivity) > ($1.live ? 1 : 0, $1.lastActivity) }
        for row in candidates {
            guard let p = profiles.first(where: { $0.id == row.profileId }), p.state == .ready,
                  let url = index.transcriptURL(sessionId: row.sessionId, profile: p),
                  let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
                  Self.due(entries[row.sessionId], size: size, now: t) else { continue }
            var details = ModelHistory()
            details.update(url)
            let replies = details.spans.reduce(0) { $0 + $1.replies }
            guard replies >= Self.minimumReplies else {
                entries[row.sessionId] = .init(name: entries[row.sessionId]?.name, size: size, at: t, failed: false)
                try? store.save(entries)
                continue
            }
            recent.append(t)
            let name = namer.name(excerpt: SessionNamer.excerpt(details: details, folder: row.cwd), profile: p)
            entries[row.sessionId] = .init(name: name ?? entries[row.sessionId]?.name, size: size, at: t, failed: name == nil)
            try? store.save(entries)
            return name != nil
        }
        return false
    }

    /// Never tried; or too short last time and has grown; or failed over an hour ago; or named
    /// but the chat has since at least doubled.
    static func due(_ e: SessionNameStore.Entry?, size: Int, now: Date) -> Bool {
        guard let e else { return true }
        if e.failed { return now.timeIntervalSince(e.at) >= 3600 }
        if e.name == nil { return size >= e.size + 20_000 }
        return size >= 2 * e.size && size - e.size >= 200_000
    }
}

/// Sets the Terminal title of each running chat to "Profile · chat name" by writing a title
/// sequence to its terminal. Writes only when the title changes.
public protocol TerminalTitleWriting {
    func ttyPath(pid: Int32) -> String?
    func write(_ title: String, toTTY path: String) -> Bool
}

public struct TerminalTitleWriter: TerminalTitleWriting {
    public init() {}

    public func ttyPath(pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let dev = info.kp_eproc.e_tdev
        guard dev != -1, let name = devname(dev, S_IFCHR) else { return nil }
        return "/dev/" + String(cString: name)
    }

    /// Only a terminal device owned by this user.
    public func write(_ title: String, toTTY path: String) -> Bool {
        let fd = open(path, O_WRONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        guard isatty(fd) == 1, fstat(fd, &st) == 0, st.st_uid == getuid() else { return false }
        let bytes = Array("\u{1b}]0;\(TitleText.clean(title, max: 80))\u{07}".utf8)
        return Darwin.write(fd, bytes, bytes.count) == bytes.count
    }
}

public final class TitleSync {
    let writer: TerminalTitleWriting
    private var written: [Int32: String] = [:]

    public init(writer: TerminalTitleWriting = TerminalTitleWriter()) { self.writer = writer }

    public static func title(for row: SessionRow, profile: Profile?) -> String {
        TitleText.clean((profile?.displayName ?? "Claude") + " · " + row.title, max: 80)
    }

    /// Returns how many titles it wrote. A chat with no name or folder yet keeps the wrapper's title.
    @discardableResult
    public func sync(rows: [SessionRow], profiles: [Profile]) -> Int {
        var count = 0
        var stillLive: Set<Int32> = []
        for row in rows where row.live && row.title != "Untitled" && row.entrypoint == "cli" {
            guard let pid = row.pid else { continue }
            stillLive.insert(pid)
            let title = Self.title(for: row, profile: profiles.first { $0.id == row.profileId })
            guard written[pid] != title, let tty = writer.ttyPath(pid: pid), writer.write(title, toTTY: tty) else { continue }
            written[pid] = title
            count += 1
        }
        written = written.filter { stillLive.contains($0.key) }
        return count
    }
}
