import AppKit
import CryptoKit
import ServiceManagement

/// The same executable runs without AppKit when launchd starts the daily agent.
enum CacheCare {
    static let label = "com.zyapps.StatPeek.cache-care"
    static var agent: SMAppService { .agent(plistName: label + ".plist") }
    static var log: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/StatPeek-cache-care.log")
    }

    static func setEnabled(_ enable: Bool) throws {
        let service = agent
        switch (enable, service.status) {
        case (true, .notRegistered), (true, .notFound): try service.register()
        case (false, .enabled), (false, .requiresApproval): try service.unregister()
        default: break
        }
    }

    static func command(_ arguments: [String]) -> Int32? {
        do {
            switch arguments {
            case ["--daily-cache-care"]: return try run(apply: true)
            case ["--check-cache-care"]: return try run(apply: false)
            case ["--enable-cache-care"]: try setEnabled(true)
            case ["--disable-cache-care"]: try setEnabled(false)
            case ["--cache-care-status"]: break
            default: return nil
            }
            print("Cache care status", agent.status.rawValue)
            return 0
        } catch {
            print("StatPeek", error)
            return 1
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
        FileHandle.standardOutput.write(result)
        if apply {
            try result.write(to: log, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: log.path)
        }
        return process.terminationStatus
    }
}
