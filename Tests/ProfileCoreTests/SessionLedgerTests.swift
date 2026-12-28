import Foundation
import Testing
@testable import ProfileCore

/// The wrapper keeps one ledger file per chat. These tests read hand-written files like the ones
/// it writes, and check how each end is judged and what is reopened.
@Suite struct SessionLedgerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let chat = "11111111-2222-3333-4444-555555555555"

    private func write(_ s: Sandbox, key: String, profile: String = "builtin", sessionId: String? = nil, started: Date,
                       end: (code: Int, hangup: Int, after: TimeInterval)? = nil, pid: Int32 = 50) throws {
        let ledger = SessionLedger(locator: s.locator)
        try FileManager.default.createDirectory(at: ledger.dir, withIntermediateDirectories: true)
        var o: [String: Any] = ["pid": pid, "profileId": profile, "sessionId": sessionId ?? chat, "cwd": "/w", "tty": "",
                                "started": started.timeIntervalSince1970, "state": "running"]
        if let end {
            o["state"] = "ended"
            o["exitCode"] = end.code
            o["hangup"] = end.hangup
            o["terminated"] = 0
            o["ended"] = started.timeIntervalSince1970 + end.after
        }
        try JSONSerialization.data(withJSONObject: o).write(to: ledger.dir.appendingPathComponent(key + ".json"))
    }

    @Test func eachEndIsJudged() {
        func c(_ code: Int, hangup: Bool = false, ran: TimeInterval = 600, power: Bool = false) -> LedgerOutcome {
            SessionLedger.classify(code: code, hangup: hangup, terminated: false, ran: ran, cutByPowerOff: power, minimumRun: 30)
        }
        #expect(c(0) == .ended)
        #expect(c(130) == .stopped && c(143) == .stopped)
        #expect(c(137) == .crashed && c(139) == .crashed)
        #expect(c(1) == .crashed)
        #expect(c(1, ran: 3) == .failed)
        #expect(c(1, hangup: true) == .closed)
        #expect(c(1, hangup: true, power: true) == .interrupted)
    }

    @Test func aRunningEntryWhoseShellIsGoneWasCutOff() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        try write(s, key: "a", started: now, pid: 50)
        let alive = SessionLedger(locator: s.locator, processes: FakeProcesses(alive: [50], starts: [50: now]))
        #expect(alive.entries().map(\.outcome) == [.running])
        let gone = SessionLedger(locator: s.locator, processes: FakeProcesses())
        #expect(gone.entries().map(\.outcome) == [.interrupted])
    }

    @Test func windowsClosedByAShutdownAreReopenedButNotOnesClosedByHand() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let ledger = SessionLedger(locator: s.locator, processes: FakeProcesses())
        try write(s, key: "byhand", sessionId: "22222222-2222-3333-4444-555555555555", started: now, end: (1, 1, 60))
        #expect(ledger.entries().first?.outcome == .closed)
        ledger.notePowerOff(now.addingTimeInterval(59))
        #expect(ledger.entries().first?.outcome == .interrupted)
    }

    @Test func pendingSkipsHandledRunningAndReopenedChats() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let ledger = SessionLedger(locator: s.locator, processes: FakeProcesses())
        let recent = Date().addingTimeInterval(-600)
        try write(s, key: "crash", started: recent, end: (137, 0, 60))
        #expect(ledger.pending(liveSessionIds: []).map(\.key) == ["crash"])
        #expect(ledger.pending(liveSessionIds: [chat]).isEmpty)
        let old = SessionLedger(locator: s.locator, processes: FakeProcesses())
        #expect(old.pending(now: Date().addingTimeInterval(2 * 24 * 3600), liveSessionIds: []).isEmpty)
        ledger.markHandled(ledger.entries()[0], note: "restored " + chat)
        #expect(ledger.pending(liveSessionIds: []).isEmpty)
        #expect(ledger.restoreCount(sessionId: chat, within: 3600) == 1)
        try write(s, key: "crash2", sessionId: "33333333-2222-3333-4444-555555555555", started: recent, end: (137, 0, 60))
        try write(s, key: "again", sessionId: "33333333-2222-3333-4444-555555555555", started: recent.addingTimeInterval(120), end: (0, 0, 60))
        #expect(ledger.pending(liveSessionIds: []).isEmpty, "the user already reopened it")
    }

    @Test func anUnsavedChatStaysInTheListAndCrashesAreLabelled() throws {
        let s = try Sandbox(); defer { s.cleanup() }
        let p = try s.store.defaultProfile()
        try write(s, key: "gone", started: now, end: (137, 0, 60))
        let rows = SessionIndex(locator: s.locator, processes: FakeProcesses()).sessions(for: [p]).rows
        #expect(rows.count == 1)
        #expect(rows.first?.sessionId == chat && rows.first?.saved == false && rows.first?.outcome == .crashed && rows.first?.cwd == "/w")
    }
}
