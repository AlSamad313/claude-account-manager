import Foundation

public protocol ProcessInfoProviding {
    func isAlive(pid: Int32) -> Bool
    func startTime(pid: Int32) -> Date?
    func signal(pid: Int32, _ sig: Int32) -> Bool
    /// The process's short name, such as "claude".
    func name(pid: Int32) -> String?
    /// The process's current folder.
    func cwd(pid: Int32) -> String?
}

extension ProcessInfoProviding {
    public func name(pid: Int32) -> String? { nil }
    public func cwd(pid: Int32) -> String? { nil }
}

public struct ProcessInfoProvider: ProcessInfoProviding {
    public init() {}

    public func isAlive(pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    public func startTime(pid: Int32) -> Date? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(t.tv_sec))
    }

    public func signal(pid: Int32, _ sig: Int32) -> Bool { kill(pid, sig) == 0 }

    public func name(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }

    public func cwd(pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
        return path.isEmpty ? nil : path
    }
}

public struct LiveRecord: Equatable, Sendable {
    public var pid: Int32
    public var sessionId: String
    public var procStart: Date?
    public var cwd: String?
    public var status: String?
    public var entrypoint: String?
    public var name: String?
}

/// Finds running sessions three ways, best first:
/// 1. Claude Code's sessions/<pid>.json records, when it writes them. Newer versions don't.
/// 2. The wrapper's records in ~/.claude-profiles/run/live, which name the chat exactly.
/// 3. The names of Claude Code's sessions/<pid>.<hash>.key files. Only the name is used, for the
///    process ID; the file itself holds a token and is never opened. The chat is unknown then.
/// Results are not filtered, because the display filter must never apply to safety checks.
public struct LiveSessionReader {
    public let locator: ConfigLocator
    public let processes: ProcessInfoProviding
    /// A record that cannot be read could be a session starting up, so it counts as live for this long.
    public var unreadableGrace: TimeInterval = 60

    public init(locator: ConfigLocator, processes: ProcessInfoProviding = ProcessInfoProvider()) {
        self.locator = locator
        self.processes = processes
    }

    /// procStart is a date string in UTC. `ps -o lstart` prints local time, so never compare with that.
    public static func parseProcStart(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let normal = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return f.date(from: normal)
    }

    public func isLive(_ r: LiveRecord) -> Bool {
        guard processes.isAlive(pid: r.pid) else { return false }
        guard let recorded = r.procStart, let actual = processes.startTime(pid: r.pid) else { return true }
        return abs(recorded.timeIntervalSince(actual)) <= 1
    }

    public func liveRecords(for p: Profile) -> [LiveRecord] {
        read(p).records.filter(isLive)
    }

    /// True if anything may be running. An unreadable, recent record counts, so a safety check
    /// fails closed.
    public func hasLiveSession(_ p: Profile) -> Bool {
        let r = read(p)
        return r.unreadableRecent || r.records.contains(where: isLive)
    }

    private func read(_ p: Profile) -> (records: [LiveRecord], unreadableRecent: Bool) {
        let dir = locator.configDir(for: p).appendingPathComponent("sessions")
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        var records: [LiveRecord] = []
        var unreadableRecent = false
        for name in names where name.hasSuffix(".json") {
            let url = dir.appendingPathComponent(name)
            if let rec = Self.parse(url) {
                records.append(rec)
            } else if let m = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                      Date().timeIntervalSince(m) < unreadableGrace {
                unreadableRecent = true
            }
        }
        var seen = Set(records.map(\.pid))
        for r in wrapperRecords(p) + keyRecords(names) where !seen.contains(r.pid) {
            records.append(r)
            seen.insert(r.pid)
        }
        return (records, unreadableRecent)
    }

    public var wrapperDir: URL { locator.profilesRoot.appendingPathComponent("run/live") }

    /// A wrapper record counts only while its process runs and started just before the record was
    /// written, so a reused process ID never matches.
    private func wrapperRecords(_ p: Profile) -> [LiveRecord] {
        let fm = FileManager.default
        var out: [LiveRecord] = []
        for name in (try? fm.contentsOfDirectory(atPath: wrapperDir.path)) ?? [] where name.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: wrapperDir.appendingPathComponent(name)),
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  o["profileId"] as? String == p.id, let pid = (o["pid"] as? NSNumber)?.int32Value,
                  let started = (o["started"] as? NSNumber)?.doubleValue,
                  let actual = Self.verified(pid: pid, startedAround: started, processes) else { continue }
            let sid = (o["sessionId"] as? String).flatMap { UUID(uuidString: $0) != nil ? $0.lowercased() : nil }
            out.append(LiveRecord(pid: pid, sessionId: sid ?? Self.unknownChatID(pid), procStart: actual,
                                  cwd: (o["cwd"] as? String) ?? processes.cwd(pid: pid), status: nil, entrypoint: "cli", name: nil))
        }
        return out
    }

    static func verified(pid: Int32, startedAround started: Double, _ processes: ProcessInfoProviding) -> Date? {
        guard processes.isAlive(pid: pid), let actual = processes.startTime(pid: pid) else { return nil }
        let gap = started - actual.timeIntervalSince1970
        return gap >= -2 && gap <= 120 ? actual : nil
    }

    /// From file names alone. A process that is no longer Claude Code means the ID was reused.
    private func keyRecords(_ names: [String]) -> [LiveRecord] {
        names.compactMap { name -> LiveRecord? in
            guard name.hasSuffix(".key"), let m = name.wholeMatch(of: #/(\d+)\.[0-9a-f]{64}\.key/#),
                  let pid = Int32(m.1), processes.isAlive(pid: pid) else { return nil }
            if let n = processes.name(pid: pid), !n.lowercased().contains("claude") { return nil }
            return LiveRecord(pid: pid, sessionId: Self.unknownChatID(pid), procStart: processes.startTime(pid: pid),
                              cwd: processes.cwd(pid: pid), status: nil, entrypoint: "cli", name: nil)
        }
    }

    /// A running process whose chat isn't known. Not a UUID, so it can never be resumed.
    public static func unknownChatID(_ pid: Int32) -> String { "running-\(pid)" }

    /// Deletes wrapper records whose process has ended. They live in the app's own folder.
    public func pruneWrapperRecords() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: wrapperDir.path)) ?? [] where name.hasSuffix(".json") || name.hasSuffix(".tmp") {
            let url = wrapperDir.appendingPathComponent(name)
            guard let m = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date, Date().timeIntervalSince(m) > 120 else { continue }
            let o = (try? Data(contentsOf: url)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            let pid = (o?["pid"] as? NSNumber)?.int32Value
            let started = (o?["started"] as? NSNumber)?.doubleValue
            if let pid, let started, Self.verified(pid: pid, startedAround: started, processes) != nil { continue }
            try? fm.removeItem(at: url)
        }
    }

    static func parse(_ url: URL) -> LiveRecord? {
        guard let data = try? Data(contentsOf: url),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pid = (o["pid"] as? NSNumber)?.int32Value,
              let sessionId = o["sessionId"] as? String,
              let start = o["procStart"] as? String else { return nil }
        return LiveRecord(pid: pid, sessionId: sessionId, procStart: parseProcStart(start), cwd: o["cwd"] as? String,
                          status: o["status"] as? String, entrypoint: o["entrypoint"] as? String, name: o["name"] as? String)
    }
}
