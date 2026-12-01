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

    static func perform(run: (Command) -> Outcome = execute) -> String {
        let disk = run(.thumbnails) == .completed ? "缩略图缓存已清理" : "缩略图清理失败"
        let memory: String
        switch run(.memory) {
        case .completed: memory = "内存缓存已清理"
        case .cancelled: memory = "内存清理已取消"
        case .failed: memory = "内存清理失败"
        }
        return disk + " · " + memory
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
