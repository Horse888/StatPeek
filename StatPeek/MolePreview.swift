import Foundation
import Darwin
import AppKit

/// Mole 1.67 writes its normal, human-readable preview into the user's config.
/// Consume only this run's private, NUL-delimited ledger. No displayed string,
/// command output or estimate is ever used as a deletion instruction.
struct MolePreview: Sendable {
    enum Failure: Error {
        case missing, incompatible, timeout, incomplete

        var message: String {
            switch self {
            case .missing: "未找到 Homebrew 安装的 Mole。可使用快速检查。"
            case .incompatible: "此版本的 Mole 暂不支持安全预览。可使用快速检查。"
            case .timeout: "Mole 扫描超时，已停止。请重试或使用快速检查。"
            case .incomplete: "无法完成安全预扫描。请重试或使用快速检查。"
            }
        }
    }

    struct Entry: Sendable {
        let relative: String
        let estimate: Int64?
    }

    let entries: [Entry]
    let hints: [String]

    init(ledger: Data, output: String, home: URL) throws {
        guard output.contains("Dry run complete - no changes made"),
              ledger.isEmpty || ledger.last == 0 else { throw Failure.incomplete }
        let fields = ledger.split(separator: 0, maxSplits: 6 * 8192 + 1, omittingEmptySubsequences: false).dropLast()
        guard fields.count.isMultiple(of: 6), fields.count <= 6 * 8192 else { throw Failure.incomplete }
        var seen = Set<String>(), records = [Entry]()
        let prefix = home.path + "/"
        for i in stride(from: 0, to: fields.count, by: 6) {
            try Task.checkCancellation()
            guard !fields[i].isEmpty, let count = Int(String(decoding: fields[i + 2], as: UTF8.self)), count > 0,
                  let kb = Int64(String(decoding: fields[i + 1], as: UTF8.self)), kb >= 0, kb <= Int64.max / 1024,
                  let known = Bool(String(decoding: fields[i + 3], as: UTF8.self)),
                  let path = String(data: fields[i + 5], encoding: .utf8) else { throw Failure.incomplete }
            guard path.hasPrefix(prefix), path.utf8.count < Int(PATH_MAX), !DiskCleanup.CodexLibrary.contains(path),
                  !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { continue }
            let relative = String(path.dropFirst(prefix.count))
            guard !relative.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
                $0.isEmpty || $0 == "." || $0 == ".."
            }), seen.insert(relative).inserted else { continue }
            records.append(Entry(relative: relative, estimate: known ? kb * 1024 : nil))
        }
        entries = records
        // Display only known labels and a size, never raw terminal text.
        let labels = ["Simulator data": "模拟器数据", "Gradle caches": "Gradle 缓存",
                      "FVM Flutter SDKs": "Flutter SDK", "AI agent worktrees": "AI 工作树",
                      "Build artifacts": "项目构建产物"]
        hints = output.split(separator: "\n").compactMap { line in
            guard line.utf8.count < 4096 else { return nil }
            let parts = line.trimmingCharacters(in: .whitespaces).components(separatedBy: " · ")
            guard parts.count >= 2, parts[0].hasPrefix("⊙ "),
                  let label = labels[String(parts[0].dropFirst(2))],
                  let range = parts[1].range(of: #"[0-9]+(?:\.[0-9]+)?[KMGT]?B\+?"#, options: .regularExpression)
            else { return nil }
            return label + "   " + parts[1][range]
        }
    }

    private static let profile = #"""
    (version 1)
    (allow default)
    (deny network*)
    (deny file-write*)
    (allow file-write* (subpath (param "WORK")) (literal "/dev/null") (regex #"^/dev/fd/[0-9]+$"))
    (deny process-exec (literal "/usr/bin/sudo"))
    """#

    // Enter the installed clean module at its actual CLI entry point. Redirect
    // its report before main runs, and preserve the binary ledger before EXIT.
    private static let script = #"""
    set -euo pipefail
    umask 077
    mktemp() {
        if [ "$#" -eq 0 ]; then /usr/bin/mktemp "$TMPDIR/mole.XXXXXX"
        else /usr/bin/mktemp "$@"; fi
    }
    source "$1"
    [[ "$DRY_RUN" == true && "$MOLE_DRY_RUN" == 1 ]] || exit 2
    CLEAN_PREVIEW_FINAL_FILE="$TMPDIR/preview"
    EXPORT_LIST_FILE="$CLEAN_PREVIEW_FINAL_FILE"
    finish_preview() {
        local rc=$?
        if [[ $rc == 0 && "$DRY_RUN" == true && -f "$CLEAN_PREVIEW_LEDGER_FILE" ]]; then
            /bin/cat "$CLEAN_PREVIEW_LEDGER_FILE" > "$TMPDIR/ledger" || rc=1
        fi
        cleanup EXIT "$rc"
        exit "$rc"
    }
    trap finish_preview EXIT
    main --dry-run
    """#

    private static let scanLock = NSLock()

    static func run(includeExternal: Bool) throws -> Self {
        guard scanLock.try() else { throw Failure.incomplete }
        defer { scanLock.unlock() }
        try Task.checkCancellation()
        let fm = FileManager.default
        guard let root = ["/opt/homebrew", "/usr/local"].map({ $0 + "/opt/mole/libexec" })
            .first(where: { fm.isReadableFile(atPath: $0 + "/bin/clean.sh") }) else { throw Failure.missing }
        let module = root + "/bin/clean.sh"
        guard let cli = try? String(contentsOfFile: root + "/mole", encoding: .utf8),
              cli.range(of: #"(?m)^VERSION="1\.67\.[0-9]+"$"#, options: .regularExpression) != nil
        else { throw Failure.incompatible }

        let work = URL(fileURLWithPath: "/private/tmp/StatPeek-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        var policy = includeExternal ? profile : profile + "\n(deny file-read* (subpath \"/Volumes\"))"
        var parameters = ["-D", "WORK=" + work.path]
        // The dedicated media mounts live under the home directory. A /Volumes
        // restriction alone would still allow Mole to walk those data sets.
        for (index, library) in DiskCleanup.CodexLibrary.allCases.enumerated() {
            let key = "CODEX_\(index)"
            parameters += ["-D", key + "=" + fm.homeDirectoryForCurrentUser.path + "/" + library.rawValue]
            policy += "\n(deny file-read* (subpath (param \"\(key)\")))"
        }
        process.arguments = parameters + ["-p", policy, "/bin/bash", "--noprofile",
                             "--norc", "-c", script, "StatPeek-Mole", module]
        process.currentDirectoryURL = work
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = work.appendingPathComponent("output")
        guard fm.createFile(atPath: output.path, contents: nil) else { throw Failure.incomplete }
        let log = try FileHandle(forWritingTo: output)
        defer { try? log.close() }
        process.standardOutput = log
        process.qualityOfService = .utility
        process.environment = [
            "HOME": fm.homeDirectoryForCurrentUser.path, "USER": NSUserName(), "LOGNAME": NSUserName(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
            "TMPDIR": work.path, "MOLE_RESOLVED_TMPDIR": work.path, "MOLE_DRY_RUN": "1",
            "MO_NO_OPLOG": "1", "TERM": "dumb", "NO_COLOR": "1", "NODE_DISABLE_COMPILE_CACHE": "1"
        ]
        try waitForPreview(process, timeout: 150)
        func read(_ url: URL) throws -> Data {
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
            guard fd >= 0 else { throw Failure.incomplete }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == getuid(), info.st_size <= 2_097_152 else { throw Failure.incomplete }
            let data = try file.read(upToCount: Int(info.st_size)) ?? Data()
            guard data.count == info.st_size else { throw Failure.incomplete }
            return data
        }
        return try Self(ledger: read(work.appendingPathComponent("ledger")),
                        output: String(decoding: read(output), as: UTF8.self), home: fm.homeDirectoryForCurrentUser)
    }

    // Git and lsof are short, read-only probes. Drain while running to
    // avoid a full pipe stalling cancellation or forcing a partial result.
    static func readProbe(_ process: Process, pipe: Pipe, deadline: ContinuousClock.Instant?,
                          timeout: TimeInterval, statuses: Set<Int32> = [0]) throws -> Data {
        let end = min(deadline ?? .now.advanced(by: .seconds(timeout)), .now.advanced(by: .seconds(timeout)))
        try Task.checkCancellation()
        guard .now < end else { throw Failure.timeout }
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        defer {
            if process.isRunning {
                stop(process)
                _ = done.wait(timeout: .now() + .seconds(1))
            }
        }
        let fd = pipe.fileHandleForReading.fileDescriptor
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var data = Data()
        while true {
            try Task.checkCancellation()
            guard .now < end else { throw Failure.timeout }
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw Failure.incomplete }
            if ready == 0 { continue }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, data.count + count <= 131_072 else { throw Failure.incomplete }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        while done.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            try Task.checkCancellation()
            guard .now < end else { throw Failure.timeout }
        }
        try Task.checkCancellation()
        guard process.terminationReason == .exit, statuses.contains(process.terminationStatus) else { throw Failure.incomplete }
        return data
    }

    /// Process launches a separate process group on macOS. Stop its helpers
    /// too, but never signal the parent application's group.
    static func waitForPreview(_ process: Process, timeout: TimeInterval) throws {
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                               object: nil, queue: nil) { _ in
            stop(process)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try Task.checkCancellation()
        try process.run()
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while done.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
            if Task.isCancelled || ContinuousClock.now >= deadline {
                stop(process)
                process.waitUntilExit()
                try Task.checkCancellation()
                throw Failure.timeout
            }
        }
        try Task.checkCancellation()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw Failure.incomplete }
    }

    private static func stop(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 1, process.isRunning else { return }
        if getpgid(pid) == pid && pid != getpgrp() { kill(-pid, SIGKILL) }
        else { process.terminate() }
    }
}
