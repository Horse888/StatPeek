import Foundation

/// Only fixed system commands are accepted. The thumbnail reset runs as the current user.
enum SpaceCleanup {
    enum Command {
        case thumbnails, memory

        var executable: String {
            switch self {
            case .thumbnails: "/usr/bin/qlmanage"
            case .memory: "/usr/bin/osascript"
            }
        }

        var arguments: [String] {
            switch self {
            case .thumbnails: ["-r", "cache"]
            case .memory: ["-e", """
                try
                    do shell script "/usr/sbin/purge" with administrator privileges with prompt "StatPeek 请求回收文件缓存占用的内存。"
                on error number -128
                    return "cancelled"
                end try
                """]
            }
        }
    }

    enum Outcome { case completed, cancelled, failed }

    struct Report {
        let delta: Int64?
        let seconds: TimeInterval
        let files: DisposableFiles.Tally
        let thumbnails: Outcome
        let memory: Outcome

        var amountAndTime: String {
            let space = delta.map {
                ($0 < 0 ? "磁盘净减 " : "磁盘净增 ") + DiskFormatter.format(bytes: abs($0))
            } ?? "空间变化未知"
            return space + String(format: " · %.1f 秒", seconds)
        }

        var status: String {
            let disk = files.failed > 0 || thumbnails != .completed ? "磁盘部分未清理" : "磁盘清理完成"
            let ram: String
            switch memory {
            case .completed: ram = "内存已清理"
            case .cancelled: ram = "内存已取消"
            case .failed: ram = "内存清理失败"
            }
            return disk + " · " + ram
        }
    }

    static func perform(cleanFiles: () -> DisposableFiles.Tally = DisposableFiles.clean,
                        sample: () -> DiskSample? = { DiskSpaceReader.read(at: Date()) },
                        run: (Command) -> Outcome = execute) -> Report {
        let clock = ContinuousClock()
        let start = clock.now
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
        let memory = run(.memory)
        let elapsed = start.duration(to: clock.now).components
        return Report(delta: delta, seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                      files: files, thumbnails: thumbnails, memory: memory)
    }

    private static func execute(_ command: Command) -> Outcome {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: command.executable)
        task.arguments = command.arguments
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return .failed }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationReason == .exit, task.terminationStatus == 0 else { return .failed }
        let reply = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return reply == "cancelled" ? .cancelled : .completed
    }
}
