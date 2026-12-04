import Foundation
import Testing
@testable import ProfileCore

private final class RecordingRunner: ProcessRunning {
    var calls: [(args: [String], env: LaunchEnv?, input: String?)] = []
    var reply = #"{"type":"result","is_error":false,"result":"Fix PDF export cutting off lines"}"#
    var exitCode: Int32 = 0
    func run(executable: String, args: [String], env: LaunchEnv?, timeout: TimeInterval) -> ProcessResult {
        run(executable: executable, args: args, env: env, timeout: timeout, input: nil)
    }
    func run(executable: String, args: [String], env: LaunchEnv?, timeout: TimeInterval, input: Data?) -> ProcessResult {
        calls.append((args, env, input.map { String(decoding: $0, as: UTF8.self) }))
        return ProcessResult(stdout: reply, exitCode: exitCode)
    }
}

private final class FakeTitles: TerminalTitleWriting {
    var ttys: [Int32: String] = [:]
    var writes: [(String, String)] = []
    func ttyPath(pid: Int32) -> String? { ttys[pid] }
    func write(_ title: String, toTTY path: String) -> Bool { writes.append((title, path)); return true }
}

private func line(_ o: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self)
}

private func user(_ text: Any, meta: Bool = false) -> String {
    var o: [String: Any] = ["type": "user", "message": ["role": "user", "content": text]]
    if meta { o["isMeta"] = true }
    return line(o)
}

private func reply(_ id: String) -> String {
    line(["type": "assistant", "message": ["id": id, "model": "claude-opus-5-5", "content": [["type": "text", "text": "ok"]]]])
}

@Suite struct TitleTextTests {
    /// Names reach a terminal, so an escape sequence in one must never get through.
    @Test func controlAndFormatCharactersAreRemoved() {
        let hostile = "Fix\u{1b}]0;pwned\u{07} the\nbuild\u{202E}\u{0000}"
        let clean = TitleText.clean(hostile)
        #expect(!clean.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
        #expect(clean == "Fix ]0;pwned the build")
    }

    @Test func quotesFullStopsAndLengthAreTidied() {
        #expect(TitleText.clean("  \"Fix the PDF export.\"  ") == "Fix the PDF export")
        let long = TitleText.clean(String(repeating: "word ", count: 30), max: 20)
        #expect(long.count <= 20 && long.hasSuffix("…"))
    }
}

@Suite struct SessionNamerTests {
    private func setup() throws -> (Sandbox, RecordingRunner, SessionNamer, Profile) {
        let s = try Sandbox()
        let bin = s.home.appendingPathComponent("realbin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent("claude"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("claude").path)
        let r = RecordingRunner()
        let cli = ClaudeCLI(locator: s.locator, runner: r, binary: ClaudeBinaryLocator(locator: s.locator, path: bin.path))
        let p = try s.store.create(displayName: "Work", commandName: "work", color: "#000000")
        return (s, r, SessionNamer(cli: cli), p)
    }

    @Test func itAsksHaikuOnTheChatsOwnAccountWithoutSavingASession() throws {
        let (s, r, namer, p) = try setup(); defer { s.cleanup() }
        #expect(namer.name(excerpt: "Session excerpt: secret-free text", profile: p) == "Fix PDF export cutting off lines")
        let call = try #require(r.calls.first)
        for flag in ["-p", "--no-session-persistence", "--strict-mcp-config"] { #expect(call.args.contains(flag)) }
        #expect(call.args.firstIndex(of: "--model").map { call.args[$0 + 1] } == "haiku")
        #expect(call.args.firstIndex(of: "--tools").map { call.args[$0 + 1] } == "", "no tools")
        #expect(call.args.firstIndex(of: "--setting-sources").map { call.args[$0 + 1] } == "", "no hooks or plugins")
        #expect(call.env?.set["CLAUDE_CONFIG_DIR"] == p.configDir)
        #expect(call.input == "Session excerpt: secret-free text", "the excerpt goes through standard input, not the arguments")
        #expect(!call.args.contains { $0.contains("secret-free") })
    }

    @Test func aFailureOrUnusableReplyGivesNoName() throws {
        let (s, r, namer, p) = try setup(); defer { s.cleanup() }
        r.exitCode = 1
        #expect(namer.name(excerpt: "x", profile: p) == nil)
        r.exitCode = 0
        r.reply = #"{"is_error":true,"result":"rate limited"}"#
        #expect(namer.name(excerpt: "x", profile: p) == nil)
        r.reply = #"{"is_error":false,"result":"sk-abcdefghijklmnopqrstuvwxyz"}"#
        #expect(namer.name(excerpt: "x", profile: p) == nil, "a name that looks like a secret is dropped")
        r.reply = "not json"
        #expect(namer.name(excerpt: "x", profile: p) == nil)
    }

    @Test func theExcerptHoldsRequestsFilesAndRecapButNoToolOutput() throws {
        let (s, _, _, _) = try setup(); defer { s.cleanup() }
        let url = s.home.appendingPathComponent("t.jsonl")
        let lines = [user("Fix the PDF export"), user("<command-name>/model</command-name>"), user("a reminder", meta: true),
                     line(["type": "user", "message": ["content": [["type": "tool_result", "content": "SECRET TOOL OUTPUT"]]]]),
                     reply("m1"), user([["type": "text", "text": "Also add a test"]]), reply("m2"), user("Ship it"), reply("m3"),
                     line(["type": "file-history-delta", "trackingPath": "Sources/PDF.swift"]),
                     line(["type": "system", "subtype": "away_summary", "content": "Fixed the page break. (disable recaps in /config)"])]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        var d = ModelHistory()
        d.update(url)
        #expect(d.openingPrompts == ["Fix the PDF export", "Also add a test"])
        #expect(d.recentPrompts == ["Fix the PDF export", "Also add a test", "Ship it"])
        let text = SessionNamer.excerpt(details: d, folder: "/Users/me/Projects/invoice-app")
        #expect(text.contains("Folder: invoice-app") && text.contains("Ship it") && text.contains("Sources/PDF.swift") && text.contains("Fixed the page break"))
        #expect(!text.contains("SECRET TOOL OUTPUT") && !text.contains("/model") && !text.contains("a reminder"))
        #expect(text.components(separatedBy: "Fix the PDF export").count == 2, "an opening request isn't repeated as a latest one")
    }
}

@Suite struct SessionNamingTests {
    private let id = "11111111-2222-3333-4444-555555555555"

    private func world(replies: Int, title: Bool = false) throws -> (Sandbox, RecordingRunner, SessionNaming, Profile, URL) {
        let s = try Sandbox()
        let bin = s.home.appendingPathComponent("realbin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bin.appendingPathComponent("claude"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("claude").path)
        let r = RecordingRunner()
        let cli = ClaudeCLI(locator: s.locator, runner: r, binary: ClaudeBinaryLocator(locator: s.locator, path: bin.path))
        var p = try s.store.create(displayName: "Work", commandName: "work", color: "#000000")
        try s.signIn(p, uuid: "u2")
        try s.store.completeLogin(id: p.id, account: Account(accountUuid: "u2", email: "b@e.com", organizationName: nil), keychainService: nil)
        p = try #require(try s.store.load().profile(id: p.id))
        let dir = s.locator.configDir(for: p).appendingPathComponent("projects/proj")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var lines = [#"{"type":"user","cwd":"/w","entrypoint":"cli","sessionId":"\#(id)"}"#, user("Fix the export")]
        lines += (0..<replies).map { reply("m\($0)") }
        if title { lines.append(#"{"type":"ai-title","aiTitle":"Claude's own name"}"#) }
        let url = dir.appendingPathComponent(id + ".jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return (s, r, SessionNaming(store: SessionNameStore(locator: s.locator), index: SessionIndex(locator: s.locator), namer: SessionNamer(cli: cli)), p, url)
    }

    @Test func anUntitledChatIsNamedOnceAndTheListUsesTheName() throws {
        let (s, r, naming, p, _) = try world(replies: 4); defer { s.cleanup() }
        let index = SessionIndex(locator: s.locator)
        #expect(index.sessions(for: [p]).rows.first?.title == "w", "the folder, until it has a name")
        #expect(index.sessions(for: [p]).rows.first?.hasName == false)
        #expect(naming.nameNext(rows: index.sessions(for: [p]).rows, profiles: [p]))
        let row = try #require(index.sessions(for: [p]).rows.first)
        #expect(row.title == "Fix PDF export cutting off lines" && row.hasName && !row.hasOwnName)
        #expect(!naming.nameNext(rows: index.sessions(for: [p]).rows, profiles: [p]), "not named again")
        #expect(r.calls.count == 1)
        let mode = try FileManager.default.attributesOfItem(atPath: naming.store.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func claudeCodesOwnNameIsKeptAndShortChatsWait() throws {
        let (s, r, naming, p, _) = try world(replies: 5, title: true); defer { s.cleanup() }
        #expect(!naming.nameNext(rows: SessionIndex(locator: s.locator).sessions(for: [p]).rows, profiles: [p]))
        let (s2, r2, naming2, p2, _) = try world(replies: 2); defer { s2.cleanup() }
        #expect(!naming2.nameNext(rows: SessionIndex(locator: s2.locator).sessions(for: [p2]).rows, profiles: [p2]))
        #expect(r.calls.isEmpty && r2.calls.isEmpty)
    }

    @Test func retriesFollowTheRules() {
        let t = Date()
        typealias E = SessionNameStore.Entry
        #expect(SessionNaming.due(nil, size: 10, now: t))
        #expect(!SessionNaming.due(E(name: nil, size: 1000, at: t, failed: true), size: 9_999_999, now: t.addingTimeInterval(600)))
        #expect(SessionNaming.due(E(name: nil, size: 1000, at: t, failed: true), size: 1000, now: t.addingTimeInterval(3700)))
        #expect(!SessionNaming.due(E(name: nil, size: 1000, at: t, failed: false), size: 5000, now: t))
        #expect(SessionNaming.due(E(name: nil, size: 1000, at: t, failed: false), size: 30_000, now: t))
        #expect(!SessionNaming.due(E(name: "x", size: 300_000, at: t, failed: false), size: 500_000, now: t))
        #expect(SessionNaming.due(E(name: "x", size: 300_000, at: t, failed: false), size: 600_000, now: t))
    }

    @Test func aFailedAttemptIsRecordedAndNotRetriedStraightAway() throws {
        let (s, r, naming, p, _) = try world(replies: 4); defer { s.cleanup() }
        r.exitCode = 1
        let rows = SessionIndex(locator: s.locator).sessions(for: [p]).rows
        #expect(!naming.nameNext(rows: rows, profiles: [p]))
        #expect(naming.store.load()[id]?.failed == true)
        #expect(!naming.nameNext(rows: rows, profiles: [p]))
        #expect(r.calls.count == 1)
    }
}

@Suite struct TitleSyncTests {
    private func row(pid: Int32?, live: Bool = true, title: String = "Fix the export", named: Bool = true, entry: String = "cli") -> SessionRow {
        var r = SessionRow(profileId: "p", sessionId: "s\(pid ?? 0)", cwd: "/w", title: title, lastActivity: Date(), live: live, status: nil,
                           entrypoint: entry, pid: pid, procStart: nil, mayBeStale: false)
        r.hasName = named
        return r
    }

    @Test func runningNamedChatsGetProfileAndNameOnceEach() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let p = try s.store.create(displayName: "WRP", commandName: "wrp", color: "#000000")
        let fake = FakeTitles()
        fake.ttys = [10: "/dev/ttys010", 11: "/dev/ttys011", 12: "/dev/ttys012"]
        let sync = TitleSync(writer: fake)
        var rows = [row(pid: 10), row(pid: 11, title: "Untitled", named: false), row(pid: 12, live: false), row(pid: nil), row(pid: 13), row(pid: 10, entry: "claude-desktop")]
        for i in rows.indices { rows[i].profileId = p.id }
        #expect(sync.sync(rows: rows, profiles: [p]) == 1)
        #expect(fake.writes.map(\.0) == ["WRP · Fix the export"] && fake.writes.first?.1 == "/dev/ttys010")
        #expect(sync.sync(rows: rows, profiles: [p]) == 0, "unchanged, so not written again")
        rows[0].title = "Renamed"
        #expect(sync.sync(rows: rows, profiles: [p]) == 1 && fake.writes.last?.0 == "WRP · Renamed")
    }

    /// Only when this process has a terminal: the real lookup finds it.
    @Test func theRealLookupFindsThisProcessesTerminal() {
        guard isatty(STDIN_FILENO) == 1, let mine = ttyname(STDIN_FILENO) else { return }
        #expect(TerminalTitleWriter().ttyPath(pid: getpid()) == String(cString: mine))
    }
}

/// End to end with a real pseudo-terminal: a child process gets it as its terminal, the lookup
/// finds it from the child's PID, and the title sequence arrives on the other end.
@Suite struct RealTerminalTitleTests {
    @Test func aTitleReachesARealTerminal() throws {
        var master: Int32 = -1, slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0, let namePtr = ttyname(slave) else { Issue.record("openpty failed"); return }
        let path = String(cString: namePtr)
        defer { close(master); close(slave) }
        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_addopen(&actions, 0, path, O_RDWR, 0)
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("5"), nil]
        guard posix_spawn(&pid, "/bin/sleep", &actions, &attr, argv, environ) == 0 else { Issue.record("spawn failed"); return }
        defer { kill(pid, SIGKILL); var st: Int32 = 0; waitpid(pid, &st, 0) }
        let writer = TerminalTitleWriter()
        usleep(100_000)
        // On macOS opening a terminal doesn't make it the controlling one, so this child may have
        // none. Either way, the lookup must agree with ps.
        #expect(writer.ttyPath(pid: pid) == psTTY(pid))
        #expect(writer.write("WRP · Fix the export", toTTY: path))
        var flags = fcntl(master, F_GETFL); flags |= O_NONBLOCK; _ = fcntl(master, F_SETFL, flags)
        var buffer = [UInt8](repeating: 0, count: 256)
        usleep(50_000)
        let n = read(master, &buffer, buffer.count)
        #expect(n > 0 && String(decoding: buffer.prefix(max(0, n)), as: UTF8.self) == "\u{1b}]0;WRP · Fix the export\u{07}")
        #expect(!writer.write("x", toTTY: "/dev/null"), "only a terminal is written to")
    }
}

/// What ps says a process's terminal is, or nil for none.
private func psTTY(_ pid: Int32) -> String? {
    let r = ProcessRunner().run(executable: "/bin/ps", args: ["-o", "tty=", "-p", String(pid)], env: nil, timeout: 5)
    let t = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty || t == "??" ? nil : "/dev/" + t
}

/// Only with CPM_REAL_SETUP set: for each running Claude Code session, read-only, the lookup must
/// agree with ps. Prints counts only.
@Suite struct RealSessionTTYTests {
    @Test func lookupsAgreeWithPS() throws {
        guard let home = ProcessInfo.processInfo.environment["CPM_REAL_SETUP"] else { return }
        let locator = ConfigLocator(home: URL(fileURLWithPath: home))
        let store = ProfileStore(locator: locator)
        let live = LiveSessionReader(locator: locator)
        var checked = 0, agree = 0, withTTY = 0
        for p in try store.load().profiles {
            for r in live.liveRecords(for: p) {
                checked += 1
                let mine = TerminalTitleWriter().ttyPath(pid: r.pid)
                if mine != nil { withTTY += 1 }
                if mine == psTTY(r.pid) { agree += 1 }
                print("REAL", p.commandName, "pid", r.pid, "name", ProcessInfoProvider().name(pid: r.pid) ?? "-", "tty", mine ?? "-",
                      "folder", r.cwd.map { ($0 as NSString).lastPathComponent } ?? "-", "chat", UUID(uuidString: r.sessionId) == nil ? "unknown" : "known")
            }
        }
        print("REAL live sessions:", checked, "with a terminal:", withTTY, "lookup agrees with ps:", agree)
        #expect(agree == checked)
    }
}
