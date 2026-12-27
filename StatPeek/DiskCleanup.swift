import Darwin
import Foundation

/// Only these generated files, directly inside the specified directories, are eligible.
/// No command line, recursive deletion or path from a preview file is ever executed.
struct DiskCleanup: Sendable {
    enum Kind: String, CaseIterable {
        case bottles = "Homebrew 下载缓存"
        case npm = "npm 调试日志"
        case simulator = "模拟器轮转日志"
        case go = "Go 编译缓存"

        case gradle = "Gradle 本地构建缓存"
        case prebuilds = "npm 预编译下载"
        case tnpm = "tnpm 调试日志"
        case metadata = "pnpm 包索引"
        case manifests = "Homebrew 软件包清单"

        var requiresMole: Bool {
            switch self {
            case .bottles, .npm, .simulator, .go: false
            default: true
            }
        }

        var directory: String {
            switch self {
            case .bottles, .manifests: "Library/Caches/Homebrew/downloads"
            case .npm: ".npm/_logs"
            case .simulator: "Library/Logs/CoreSimulator"
            case .go: "Library/Caches/go-build"
            case .gradle: ".gradle/caches/build-cache-1"
            case .prebuilds: ".npm/_prebuilds"
            case .tnpm: ".tnpm/_logs"
            case .metadata: "Library/Caches/pnpm/metadata-v1.3/registry.npmjs.org"
            }
        }

        var effect: String {
            switch self {
            case .bottles, .prebuilds, .metadata, .manifests: "再次安装时可能需要重新下载。"
            case .npm, .tnpm, .simulator: "旧日志将无法用于排查故障。"
            case .go, .gradle: "下次构建可能需要重新编译。"
            }
        }

        func matches(_ name: String) -> Bool {
            let pattern: String
            switch self {
            case .bottles: pattern = #"^[0-9a-f]{64}--[A-Za-z0-9@+_.-]+\.bottle(\.[0-9]+)?\.tar\.gz\z"#
            case .npm, .tnpm: pattern = #"^[0-9]{4}(-[0-9]{2}){2}T[0-9]{2}(_[0-9]{2}){2}_[0-9]{3}Z-debug-[0-9]+\.log\z"#
            case .simulator: pattern = #"^CoreSimulator(\.[A-Za-z0-9_-]+)*\.(prev\.log|log\.[0-9]+(\.gz)?)\z"#
            case .gradle: pattern = #"^[0-9a-f]{32}\z"#
            case .prebuilds: pattern = #"^[0-9a-f]{6}-[A-Za-z0-9@+_.-]+-darwin-(arm64|x64)\.tar\.gz\z"#
            case .metadata: pattern = #"^[a-z0-9][a-z0-9._-]*\.json\z"#
            case .manifests: pattern = #"^[0-9a-f]{64}--[A-Za-z0-9@+_.-]+\.bottle_manifest\.json\z"#
            case .go: pattern = #"^[0-9a-f]{64}-[ad]\z"#
            }
            return name.range(of: pattern, options: .regularExpression) != nil
        }
    }

    struct Item: Sendable, Equatable {
        let kind: Kind
        let parent: String
        let name: String
        let bytes: Int64
        fileprivate let directoryID: ino_t
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        fileprivate let size: off_t
        fileprivate let changed: Int
        fileprivate let nanos: Int
        var relativePath: String { parent + "/" + name }
    }

    struct Plan: Sendable {
        let items: [Item]
        let unavailable: Set<Kind>
        let protected: Set<Kind>
        let limited: Bool
        let checked: ContinuousClock.Instant
        let mole: MolePreview?

        init(items: [Item], unavailable: Set<Kind>, protected: Set<Kind>, limited: Bool = false,
             checked: ContinuousClock.Instant = .now, mole: MolePreview? = nil) {
            self.items = items
            self.unavailable = unavailable
            self.protected = protected
            self.limited = limited
            self.checked = checked
            self.mole = mole
        }

        var partial: Bool { limited || !unavailable.isEmpty }
        var expired: Bool { checked.duration(to: .now) >= .seconds(300) }
        var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
        var amount: String { items.isEmpty ? "0 B" : DiskFormatter.format(bytes: bytes) + "B" }
    }

    private static let minimumAge = 30 * 86400
    let home: URL
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) { self.home = home }

    /// An absent configuration is normal. A redirected, unreadable or unrecognised one blocks cleanup.
    private func protections() throws -> [String] {
        let path = home.path + "/.config/mole/whitelist"
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else {
            if errno == ENOENT { return [] }
            throw CocoaError(.fileReadNoPermission)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_size < 1_048_576,
              info.st_nlink == 1 else { throw CocoaError(.fileReadCorruptFile) }
        let data = try file.read(upToCount: Int(info.st_size) + 1) ?? Data()
        guard data.count == info.st_size, let text = String(data: data, encoding: .utf8),
              !text.contains("\0") else { throw CocoaError(.fileReadCorruptFile) }
        var patterns = [String]()
        for row in text.split(whereSeparator: \.isNewline) {
            var line = row.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line == "FINDER_METADATA" { continue }
            for prefix in ["~/", "$HOME/", "${HOME}/"] where line.hasPrefix(prefix) {
                line = home.path + "/" + line.dropFirst(prefix.count)
            }
            guard line.hasPrefix("/"), !line.contains("/../"), !line.contains("/./"), !line.contains("//") else { throw CocoaError(.fileReadCorruptFile) }
            while line.hasSuffix("/") && line.count > 1 { line.removeLast() }
            patterns.append(line)
        }
        return patterns
    }

    private func protected(_ relative: String, by patterns: [String]) -> Bool {
        let path = home.path + "/" + relative
        return patterns.contains { $0 == "/" || fnmatch($0, path, FNM_CASEFOLD | FNM_LEADING_DIR) == 0 }
    }

    private func withDirectory(_ relative: String, _ body: (Int32, stat) throws -> Void) throws {
        let fd = open(home.path + "/" + relative, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return }
            throw CocoaError(.fileReadNoPermission)
        }
        defer { close(fd) }
        var directory = stat(), base = stat()
        guard fstat(fd, &directory) == 0, lstat(home.path, &base) == 0,
              directory.st_uid == getuid(), directory.st_dev == base.st_dev,
              directory.st_mode & 0o022 == 0 else { throw CocoaError(.fileReadNoPermission) }
        try body(fd, directory)
    }

    private func candidate(_ kind: Kind, parent: String, name: String, fd: Int32, directory: stat,
                           cutoff: Int, rules: [String]) -> Item? {
        var s = stat()
        guard kind.matches(name), fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0,
              s.st_mode & S_IFMT == S_IFREG, s.st_uid == getuid(), s.st_dev == directory.st_dev,
              s.st_nlink == 1, s.st_flags == 0, s.st_blocks > 0, s.st_size > 0,
              max(s.st_atimespec.tv_sec, s.st_mtimespec.tv_sec, s.st_ctimespec.tv_sec) < cutoff,
              !protected(parent + "/" + name, by: rules) else { return nil }
        return Item(kind: kind, parent: parent, name: name, bytes: s.st_blocks * 512,
                    directoryID: directory.st_ino, device: s.st_dev, inode: s.st_ino, size: s.st_size,
                    changed: s.st_ctimespec.tv_sec, nanos: s.st_ctimespec.tv_nsec)
    }

    // One process-table walk per batch. Include the working directory as a positive
    // control: lsof exits with 1 even when just one requested file isn't open.
    private func busyInodes(_ items: ArraySlice<Item>) throws -> Set<ino_t> {
        var base = stat()
        guard lstat(home.path, &base) == 0 else { throw CocoaError(.fileReadUnknown) }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.currentDirectoryURL = home
        process.arguments = ["-nP", "-Fi", "--", "."] + items.map(\.relativePath)
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        process.qualityOfService = .utility
        try process.run()
        let data = try output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        guard process.terminationReason == .exit, [0, 1].contains(process.terminationStatus),
              let data, let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadUnknown) }
        var busy = Set<ino_t>()
        for field in text.split(separator: "\n") {
            switch field.first {
            case "i":
                guard let inode = ino_t(field.dropFirst()) else { throw CocoaError(.fileReadUnknown) }
                busy.insert(inode)
            case "p", "f": continue
            default: throw CocoaError(.fileReadUnknown)
            }
        }
        guard busy.contains(base.st_ino) else { throw CocoaError(.fileReadUnknown) }
        return busy
    }

    private func batches(_ items: [Item]) -> [ArraySlice<Item>] {
        stride(from: 0, to: items.count, by: 128).map { items[$0..<min($0 + 128, items.count)] }
    }

    func deepScan() throws -> Plan {
        _ = try protections()
        let preview = try MolePreview.run()
        return try scan(mole: preview)
    }

    func scan(now: Date = Date(), mole: MolePreview? = nil) throws -> Plan {
        let rules = try protections()
        var items = [Item](), unavailable = Set<Kind>(), excluded = Set<Kind>()
        let limit = 512
        let targets = Set(mole?.entries.map(\.relative) ?? [])
        var seen = Set<ino_t>()
        for kind in Kind.allCases {
            if items.count == limit { break }
            try Task.checkCancellation()
            let root = kind.directory
            // Only StatPeek's fixed roots can be opened. A directory hint
            // never grants recursive access or authorizes an arbitrary child.
            if kind.requiresMole && !targets.contains(root) && !targets.contains(where: { $0.hasPrefix(root + "/") }) {
                continue
            }
            if protected(root, by: rules) { excluded.insert(kind); continue }
            do {
                // Go uses fixed hexadecimal shards. Never follow arbitrary subdirectories.
                let folders = kind == .go ? (0...255).map { root + String(format: "/%02x", $0) } : [root]
                for parent in folders {
                    if items.count == limit { break }
                    try Task.checkCancellation()
                    try withDirectory(parent) { fd, directory in
                        let copy = dup(fd)
                        guard copy >= 0 else { throw CocoaError(.fileReadUnknown) }
                        guard let stream = fdopendir(copy) else { close(copy); throw CocoaError(.fileReadUnknown) }
                        defer { closedir(stream) }
                        while items.count < limit {
                            try Task.checkCancellation()
                            errno = 0
                            guard let entry = readdir(stream) else {
                                if errno != 0 { throw CocoaError(.fileReadUnknown) }
                                break
                            }
                            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
                            }
                            if kind == .go && !name.hasPrefix(parent.suffix(2)) { continue }
                            if kind.requiresMole && !targets.contains(root) && !targets.contains(parent + "/" + name) { continue }
                            if let item = candidate(kind, parent: parent, name: name, fd: fd, directory: directory,
                                                    cutoff: Int(now.timeIntervalSince1970) - Self.minimumAge, rules: rules),
                               seen.insert(item.inode).inserted {
                                items.append(item)
                            }
                        }
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { unavailable.insert(kind); items.removeAll { $0.kind == kind } }
        }
        var idle = [Item]()
        for batch in batches(items) {
            try Task.checkCancellation()
            do {
                let busy = try busyInodes(batch)
                idle.append(contentsOf: batch.filter { !busy.contains($0.inode) })
            } catch {
                unavailable.formUnion(batch.map(\.kind))
            }
        }
        return Plan(items: idle.filter { !unavailable.contains($0.kind) }, unavailable: unavailable,
                    protected: excluded, limited: items.count == limit, mole: mole)
    }

    func apply(_ plan: Plan, now: Date = Date(),
               remove: (Int32, String, Int32) -> Int32 = { unlinkat($0, $1, $2) }) -> SpaceCleanup.DiskOutcome {
        guard !plan.expired, !plan.items.isEmpty else { return .failed }
        var removed = 0
        for batch in batches(plan.items) {
            guard !Task.isCancelled, !plan.expired, let busy = try? busyInodes(batch) else { break }
            guard let rules = try? protections() else { return removed == 0 ? .failed : .skipped(plan.items.count - removed) }
            for item in batch where !busy.contains(item.inode) {
                guard !Task.isCancelled, !plan.expired else { break }
                try? withDirectory(item.parent) { fd, directory in
                    var flags: Int32 = 0
                    if #available(macOS 26, *) {
                        flags = AT_NODELETEBUSY
                    } else {
                        var pid: pid_t = 0
                        let path = home.path + "/" + item.relativePath
                        guard proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, 0, &pid,
                                               Int32(MemoryLayout<pid_t>.size)) == 0 else { return }
                    }
                    guard candidate(item.kind, parent: item.parent, name: item.name, fd: fd, directory: directory,
                                    cutoff: Int(now.timeIntervalSince1970) - Self.minimumAge, rules: rules) == item else { return }
                    var current = stat()
                    guard fstatat(fd, item.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                          current.st_dev == item.device, current.st_ino == item.inode,
                          current.st_ctimespec.tv_sec == item.changed, current.st_ctimespec.tv_nsec == item.nanos else { return }
                    if remove(fd, item.name, flags) == 0 { removed += 1 }
                }
            }
        }
        return removed == plan.items.count ? .completed : .skipped(plan.items.count - removed)
    }
}
