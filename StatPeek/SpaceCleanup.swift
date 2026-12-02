import Foundation

/// Only fixed system commands are accepted. The thumbnail reset runs as the current user.
enum SpaceCleanup {
    enum Command { case thumbnails, memory }

    enum Outcome {
        case completed, cancelled, failed

        var memoryStatus: String {
            switch self {
            case .completed: "内存已清理"
            case .cancelled: "内存已取消"
            case .failed: "内存清理失败"
            }
        }
    }

    struct MemoryReport {
        let outcome: Outcome
        let delta: Int64?
        let seconds: TimeInterval

        var summary: String {
            let duration = String(format: "%.1f 秒", seconds)
            guard outcome == .completed else { return outcome.memoryStatus + " · " + duration }
            let change = delta.map {
                ($0 < 0 ? "空闲内存净减 " : "空闲内存净增 ") + DiskFormatter.format(bytes: abs($0))
            } ?? "内存变化未知"
            return change + "\n" + outcome.memoryStatus + " · " + duration
        }
    }

    static func performMemory(sample: () -> Int64? = SystemSampler.freeMemoryBytes,
                              run: (Command) -> Outcome = execute) -> MemoryReport {
        let start = ContinuousClock.now
        let before = sample()
        let outcome = run(.memory)
        let after = sample()
        let delta = before.flatMap { startBytes in after.map { $0 - startBytes } }
        return MemoryReport(outcome: outcome, delta: delta, seconds: elapsedSeconds(since: start))
    }

    private static func elapsedSeconds(since start: ContinuousClock.Instant) -> TimeInterval {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    struct Report {
        let delta: Int64?
        let seconds: TimeInterval
        let files: DisposableFiles.Tally
        let thumbnails: Outcome

        var amountAndTime: String {
            let space = delta.map {
                ($0 < 0 ? "磁盘净减 " : "磁盘净增 ") + DiskFormatter.format(bytes: abs($0))
            } ?? "空间变化未知"
            return space + String(format: " · %.1f 秒", seconds)
        }

        var status: String {
            files.failed > 0 || thumbnails != .completed ? "磁盘部分未清理" : "磁盘清理完成"
        }
    }

    static func perform(cleanFiles: () -> DisposableFiles.Tally = DisposableFiles.clean,
                        sample: () -> DiskSample? = { DiskSpaceReader.read(at: Date()) },
                        run: (Command) -> Outcome = execute) -> Report {
        let start = ContinuousClock.now
        let before = sample()
        let files = cleanFiles()
        let thumbnails = run(.thumbnails)
        let after = sample()
        let delta: Int64?
        if let before, let after, before.volumeID == after.volumeID {
            delta = after.availableBytes - before.availableBytes
        } else {
            delta = nil
        }
        return Report(delta: delta, seconds: elapsedSeconds(since: start),
                      files: files, thumbnails: thumbnails)
    }

    private static func execute(_ command: Command) -> Outcome {
        if command == .memory { return MemoryAuthorizationSession.shared.purge() }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        task.arguments = ["-r", "cache"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return .failed }
        task.waitUntilExit()
        return task.terminationReason == .exit && task.terminationStatus == 0 ? .completed : .failed
    }
}


// The script process is unprivileged. Only its fixed purge command uses the
// system authorization dialog. A private pipe keeps the same script invocation
// alive for back-to-back requests within Apple's authorization grace period.
final class MemoryAuthorizationSession: @unchecked Sendable {
    static let shared = MemoryAuthorizationSession()
    static let script = """
        use framework "Foundation"
        use scripting additions
        set input to current application's NSFileHandle's fileHandleWithStandardInput()
        set output to current application's NSFileHandle's fileHandleWithStandardOutput()
        repeat
            set request to input's readDataOfLength:1
            if (request's |length|() as integer) is 0 then exit repeat
            set token to (current application's NSString's alloc()'s initWithData:request encoding:4) as text
            if token is not "P" then exit repeat
            try
                do shell script "/usr/sbin/purge" with administrator privileges with prompt "StatPeek 请求回收文件缓存占用的内存。"
                set reply to "1"
            on error number code
                set reply to "F"
                if code = -128 then set reply to "C"
            end try
            set response to (current application's NSString's stringWithString:reply)'s dataUsingEncoding:4
            output's writeData:response
        end repeat
        return
        """

    private struct Worker {
        let process: Process
        let input: FileHandle
        let output: FileHandle
    }

    private let queue = DispatchQueue(label: "com.zyapps.StatPeek.memory-authorization")
    private var worker: Worker?
    private var expiry: DispatchWorkItem?

    func purge() -> SpaceCleanup.Outcome {
        queue.sync {
            expiry?.cancel()
            do {
                if worker?.process.isRunning != true {
                    closeWorker()
                    worker = try launchWorker()
                }
                guard let worker else { return .failed }
                try worker.input.write(contentsOf: Data("P".utf8))
                let reply = try worker.output.read(upToCount: 1)
                guard reply == Data("1".utf8) else {
                    closeWorker()
                    return reply == Data("C".utf8) ? .cancelled : .failed
                }
                let expiry = DispatchWorkItem { [weak self] in self?.closeWorker() }
                self.expiry = expiry
                queue.asyncAfter(deadline: .now() + 300, execute: expiry)
                return .completed
            } catch {
                closeWorker()
                return .failed
            }
        }
    }

    private func launchWorker() throws -> Worker {
        let input = Pipe()
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", Self.script]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(.EIO)
        }
        try process.run()
        return Worker(process: process, input: input.fileHandleForWriting, output: output.fileHandleForReading)
    }

    private func closeWorker() {
        try? worker?.input.close() // EOF ends the script, also when StatPeek exits.
        try? worker?.output.close()
        worker = nil
        expiry = nil
    }
}
