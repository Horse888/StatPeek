import AppKit
import CryptoKit

/// Local calendar boundaries, including days with a daylight saving change.
struct CacheCareWindow {
    let start: Date
    let next: Date

    init(now: Date, calendar: Calendar = .current) {
        let time = DateComponents(hour: 4, minute: 30, second: 0)
        next = calendar.nextDate(after: now, matching: time, matchingPolicy: .nextTime)!
        start = calendar.nextDate(after: next, matching: time, matchingPolicy: .nextTime,
                                  direction: .backward)!
    }

    func due(lastRun: Date?) -> Bool {
        guard let lastRun else { return true }
        return lastRun < start
    }
}

@MainActor
final class CacheCareSchedule: NSObject {
    private static let enabledKey = "dailyCacheCareEnabled"
    private static let lastKey = "dailyCacheCareLastRun"
    private let defaults: UserDefaults
    private let operation: @Sendable () -> Bool
    private var timer: Timer?
    private(set) var running = false
    private var quitAfterRun = false

    init(defaults: UserDefaults = .standard, operation: @escaping @Sendable () -> Bool = CacheCare.perform) {
        self.defaults = defaults
        self.operation = operation
        super.init()
    }

    var enabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        set {
            defaults.set(newValue, forKey: Self.enabledKey)
            reschedule()
        }
    }

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(reschedule),
                                                         name: NSWorkspace.didWakeNotification, object: nil)
        for name in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(reschedule), name: name, object: nil)
        }
        reschedule()
    }

    /// No polling, no service registration. Repeated wake and time-change notifications coalesce.
    @objc func reschedule() {
        timer?.invalidate()
        timer = nil
        guard enabled, !quitAfterRun else { return }
        let now = Date()
        let window = CacheCareWindow(now: now)
        let alarm = Timer(fire: window.next, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.reschedule() }
        }
        alarm.tolerance = 30
        RunLoop.main.add(alarm, forMode: .common)
        timer = alarm
        guard !running, window.due(lastRun: defaults.object(forKey: Self.lastKey) as? Date) else { return }
        running = true
        Task { [operation] in
            let completed = await Task.detached(priority: .background, operation: operation).value
            if completed { defaults.set(now, forKey: Self.lastKey) }
            running = false
            if quitAfterRun { NSApp.reply(toApplicationShouldTerminate: true) }
        }
    }

    // Let a running file operation finish before the menu bar process exits.
    func shouldTerminate() -> NSApplication.TerminateReply {
        guard running else { return .terminateNow }
        quitAfterRun = true
        timer?.invalidate()
        return .terminateLater
    }
}

enum CacheCare {
    static var log: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/StatPeek-cache-care.log")
    }

    static func command(_ arguments: [String]) -> Int32? {
        if arguments == ["--check-cache-care"] { return (try? run(apply: false)) ?? 1 }
        // A stale registration from an older installation must never launch the GUI or perform work.
        if arguments.first == "--daily-cache-care" { return 64 }
        return nil
    }

    static func perform() -> Bool {
        do {
            let status = try run(apply: true)
            if status == 0 { return true }
            if status == 1 || status == 75 { return false }
            throw CocoaError(.executableLoad)
        } catch {
            let message = "开发缓存维护未完成，无法启动内置工具。请检查应用完整性及 Xcode 安装。\n"
            try? Data(message.utf8).write(to: log, options: .atomic)
            return false
        }
    }

    // Run only the reviewed, bundled program. No code, paths or flags from the caller.
    private static func run(apply: Bool) throws -> Int32 {
        guard getuid() != 0, getuid() == geteuid(),
              let url = Bundle.main.url(forResource: "cache_care", withExtension: "py") else { return 78 }
        let code = try Data(contentsOf: url)
        let digest = SHA256.hash(data: code).map { String(format: "%02x", $0) }.joined()
        guard digest == "af8ba6af6eda538bb6d9735cffb142cacfbd14ba9acbf77bee7dd7b0f86cce31" else { return 78 }
        let lock = try FileHandle(forReadingFrom: url)
        defer { try? lock.close() }
        guard flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { return 75 }
        let process = Process()
        process.qualityOfService = .background
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.arguments = ["-I", "-B", "-S", "-u", "-X", "utf8", "-"] + (apply ? ["--apply"] : [])
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
                               "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: code)
        try input.fileHandleForWriting.close()
        let result = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        if !apply { FileHandle.standardOutput.write(result) }
        if apply {
            try result.write(to: log, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
        }
        return process.terminationStatus
    }
}
