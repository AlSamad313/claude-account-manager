import Foundation
import Testing
@testable import ProfileCore

/// Newer Claude Code writes no sessions/<pid>.json, so running chats come from the wrapper's
/// records and, failing that, from the names of its .key files.
@Suite struct LiveDetectionTests {
    private let started = Date(timeIntervalSince1970: 1_800_000_000)
    private let chat = "11111111-2222-3333-4444-555555555555"

    private func wrapperRecord(_ s: Sandbox, pid: Int32, profile: String, sessionId: String, started: Date, cwd: String = "/Users/me/Projects/my-app") throws {
        let dir = s.locator.profilesRoot.appendingPathComponent("run/live")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let o: [String: Any] = ["pid": pid, "profileId": profile, "sessionId": sessionId, "cwd": cwd, "tty": "/dev/ttys009", "started": started.timeIntervalSince1970 + 1]
        try JSONSerialization.data(withJSONObject: o).write(to: dir.appendingPathComponent("\(pid).json"))
    }

    private func keyFile(_ s: Sandbox, _ p: Profile, pid: Int32) throws -> URL {
        let dir = s.locator.configDir(for: p).appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(pid).\(String(repeating: "ab", count: 32)).key")
        try Data("token".utf8).write(to: url)
        // Unreadable, to prove only the name is used.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        return url
    }

    @Test func aWrapperRecordNamesTheChatForItsOwnAccountOnly() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let a = try s.store.create(displayName: "A", commandName: "a", color: "#000000")
        let b = try s.store.defaultProfile()
        try wrapperRecord(s, pid: 41, profile: a.id, sessionId: chat, started: started)
        let reader = LiveSessionReader(locator: s.locator, processes: FakeProcesses(alive: [41], starts: [41: started]))
        let recs = reader.liveRecords(for: a)
        #expect(recs.map(\.sessionId) == [chat] && recs.first?.cwd == "/Users/me/Projects/my-app" && recs.first?.procStart == started)
        #expect(reader.liveRecords(for: b).isEmpty)
        #expect(reader.hasLiveSession(a) && !reader.hasLiveSession(b))
    }

    @Test func aReusedOrEndedProcessIDNeverMatches() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let a = try s.store.create(displayName: "A", commandName: "a", color: "#000000")
        try wrapperRecord(s, pid: 41, profile: a.id, sessionId: chat, started: started)
        let reused = FakeProcesses(alive: [41], starts: [41: started.addingTimeInterval(3600)])
        #expect(LiveSessionReader(locator: s.locator, processes: reused).liveRecords(for: a).isEmpty)
        #expect(LiveSessionReader(locator: s.locator, processes: FakeProcesses()).liveRecords(for: a).isEmpty)
    }

    @Test func aRecordWithNoValidChatIDGetsOneThatCanNeverBeResumed() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let a = try s.store.create(displayName: "A", commandName: "a", color: "#000000")
        try wrapperRecord(s, pid: 41, profile: a.id, sessionId: "", started: started)
        let recs = LiveSessionReader(locator: s.locator, processes: FakeProcesses(alive: [41], starts: [41: started])).liveRecords(for: a)
        #expect(recs.map(\.sessionId) == ["running-41"])
        #expect(UUID(uuidString: recs[0].sessionId) == nil)
    }

    @Test func keyFileNamesShowRunningChatsWithoutBeingOpened() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let p = try s.store.defaultProfile()
        let key = try keyFile(s, p, pid: 77)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path) }
        let procs = FakeProcesses(alive: [77], starts: [77: started], names: [77: "claude"], cwds: [77: "/Users/me/Projects/game"])
        let reader = LiveSessionReader(locator: s.locator, processes: procs)
        #expect(reader.liveRecords(for: p).map(\.cwd) == ["/Users/me/Projects/game"])
        #expect(reader.hasLiveSession(p), "safety checks see it")
        let other = FakeProcesses(alive: [77], starts: [77: started], names: [77: "Safari"])
        #expect(!LiveSessionReader(locator: s.locator, processes: other).hasLiveSession(p), "a reused ID now held by another program")
        #expect(!LiveSessionReader(locator: s.locator, processes: FakeProcesses()).hasLiveSession(p))
    }

    @Test func theWrapperRecordWinsOverTheKeyNameForTheSameProcess() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let p = try s.store.defaultProfile()
        let key = try keyFile(s, p, pid: 41)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path) }
        try wrapperRecord(s, pid: 41, profile: p.id, sessionId: chat, started: started)
        let recs = LiveSessionReader(locator: s.locator, processes: FakeProcesses(alive: [41], starts: [41: started], names: [41: "claude"])).liveRecords(for: p)
        #expect(recs.map(\.sessionId) == [chat])
    }

    @Test func endedRecordsArePrunedAndRunningOnesKept() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let p = try s.store.defaultProfile()
        try wrapperRecord(s, pid: 41, profile: p.id, sessionId: chat, started: started)
        try wrapperRecord(s, pid: 42, profile: p.id, sessionId: chat, started: started)
        try wrapperRecord(s, pid: 43, profile: p.id, sessionId: chat, started: started)
        let dir = s.locator.profilesRoot.appendingPathComponent("run/live")
        let old = Date().addingTimeInterval(-600)
        for pid in [41, 42] { try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir.appendingPathComponent("\(pid).json").path) }
        LiveSessionReader(locator: s.locator, processes: FakeProcesses(alive: [41], starts: [41: started])).pruneWrapperRecords()
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(left == ["41.json", "43.json"], "41 still runs, 42 ended, 43 is too new to judge")
    }

    @Test func untitledChatsShowTheirFolderAndHomeStaysUntitled() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let p = try s.store.defaultProfile()
        try wrapperRecord(s, pid: 41, profile: p.id, sessionId: chat, started: started)
        try wrapperRecord(s, pid: 42, profile: p.id, sessionId: "22222222-3333-4444-5555-666666666666", started: started, cwd: s.home.path)
        let index = SessionIndex(locator: s.locator, processes: FakeProcesses(alive: [41, 42], starts: [41: started, 42: started]))
        let titles = Dictionary(uniqueKeysWithValues: index.sessions(for: [p]).rows.map { ($0.pid ?? 0, $0.title) })
        #expect(titles[41] == "my-app" && titles[42] == "Untitled")
        #expect(index.sessions(for: [p]).rows.allSatisfy { !$0.hasName })
    }
}
