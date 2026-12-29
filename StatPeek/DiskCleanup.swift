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

        case flutter = "Flutter 测试缓存"
        case python = "Python 字节码"
        case ruff = "Ruff 检查索引"
        case dex = "Android 编译中间文件"

        var project: Bool { [.flutter, .python, .ruff, .dex].contains(self) }
        var standalone: Bool { [.flutter, .python, .ruff].contains(self) }
        var needsReview: Bool { [.dex, .gradle, .npm, .tnpm, .simulator].contains(self) }

        var requiresMole: Bool {
            switch self {
            case .bottles, .npm, .simulator, .go: false
            default: true
            }
        }

        var directory: String {
            switch self {
            case .bottles, .manifests: "Library/Caches/Homebrew/downloads"
            case .flutter: "build/test_cache/build"
            case .python: "src/__pycache__"
            case .ruff: ".ruff_cache"
            case .dex: "build/app/intermediates/dex"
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
            case .flutter: "下次 Flutter 测试会重新编译。"
            case .python: "保留同名 .py 源码，下次导入时重新生成。"
            case .ruff: "下次 Ruff 检查会重新索引。"
            case .dex: "下次 Android 构建需重新合并字节码，可能较慢。"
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
            case .flutter: pattern = #"^[a-f0-9]{32}\.cache\.dill\.track\.dill\z"#
            case .python: pattern = #"^[a-zA-Z_][a-zA-Z0-9_]*\.cpython-3[0-9]{1,2}\.pyc\z"#
            case .ruff: pattern = #"^[0-9]{1,20}\z"#
            case .dex: pattern = #"^classes[0-9]*\.dex\z"#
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
        let base: URL
        let volume: Volume
        let matchedRules: [String]
        let gradle: GradleEntry?
        var title: String {
            if kind == .flutter {
                let parent = base.deletingLastPathComponent()
                if parent.lastPathComponent == "apps" {
                    let levels = parent.path.hasSuffix("/cross-platform/flutter/apps") ? 3 : 1
                    let project = parent.pathComponents.dropLast(levels).last ?? ""
                    return project + " · " + base.lastPathComponent + " 测试缓存"
                }
                let name = ["app", "flutter"].contains(base.lastPathComponent) ? base.deletingLastPathComponent().lastPathComponent : base.lastPathComponent
                return name + " · 测试缓存"
            }
            return gradle.map { "Gradle · " + $0.version + " 资源压缩" } ?? kind.rawValue
        }
        var effect: String { gradle.map { $0.task + " · 下次构建需重新压缩资源。" } ?? kind.effect }
        var needsException: Bool { !matchedRules.isEmpty }
        var path: String { base.path + "/" + relativePath }
        fileprivate let directoryID: ino_t
        fileprivate let device: dev_t
        let inode: ino_t
        fileprivate let size: off_t
        let changed: Int
        let nanos: Int
        var relativePath: String { parent + "/" + name }
    }

    struct Plan: Sendable {
        enum Source: Sendable { case panel, quick, external, mole }
        let source: Source
        let items: [Item]
        let unavailable: Set<Kind>
        let protected: Set<Kind>
        let limited: Bool
        let checked: ContinuousClock.Instant
        let mole: MolePreview?
        let notes: [Note]
        let includesExternal: Bool
        var internalItems: [Item] { items.filter { !$0.volume.external } }
        var internalAmount: String {
            let total = internalItems.reduce(Int64.zero) { $0 + $1.bytes }
            return total == 0 ? "0 B" : DiskFormatter.format(bytes: total) + "B"
        }

        private(set) var selectionConfirmed = false

        // A preview or an intermediate selection alone never authorizes a bypass.
        func confirmedSelection(_ indices: IndexSet) -> Plan? {
            guard var result = selecting(indices),
                  source != .panel || !result.items.contains(where: { $0.needsException || $0.gradle != nil })
            else { return nil }
            result.selectionConfirmed = true
            return result
        }

        func selecting(_ indices: IndexSet) -> Plan? {
            guard !indices.isEmpty, !expired, indices.allSatisfy(items.indices.contains) else { return nil }
            let selected = indices.map { items[$0] }
            guard let first = selected.first,
                  selected.allSatisfy({ $0.device == first.device && $0.volume == first.volume && !CodexLibrary.contains($0.base.path) }),
                  !first.volume.external || (includesExternal && first.volume.local && first.volume.id != nil),
                  source != .external || (first.volume.external &&
                      selected.allSatisfy { $0.kind.standalone || $0.gradle != nil }) else { return nil }
            return Plan(items: selected, unavailable: unavailable, protected: protected,
                        limited: limited, checked: checked, mole: mole, includesExternal: includesExternal, quick: source == .quick)
        }

        init(items: [Item], unavailable: Set<Kind>, protected: Set<Kind>, limited: Bool = false,
             checked: ContinuousClock.Instant = .now, mole: MolePreview? = nil, notes: [Note] = [],
             includesExternal: Bool = false, quick: Bool = false) {
            self.source = mole != nil ? .mole : includesExternal ? .external : quick ? .quick : .panel
            self.items = items
            self.unavailable = unavailable
            self.protected = protected
            self.limited = limited
            self.checked = checked
            self.mole = mole
            self.notes = notes
            self.includesExternal = includesExternal
        }

        var partial: Bool { limited || !unavailable.isEmpty }
        var expired: Bool { checked.duration(to: .now) >= .seconds(300) }
        var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
        var amount: String { items.isEmpty ? "0 B" : DiskFormatter.format(bytes: bytes) + "B" }
    }

    static let minimumAge = 30 * 86400
    static let cacheQuietPeriod = 86400
    let home: URL
    let probeDeadline: ContinuousClock.Instant?
    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, probeDeadline: ContinuousClock.Instant? = nil) {
        self.home = home
        self.probeDeadline = probeDeadline
    }

    /// An absent configuration is normal. A redirected, unreadable or unrecognised one blocks cleanup.
    private func protections() throws -> [String] { try configuration("whitelist") }

    func configuration(_ name: String) throws -> [String] {
        let path = home.path + "/.config/mole/" + name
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

    func protected(_ relative: String, by patterns: [String]) -> Bool {
        !matchingRules(relative, by: patterns).isEmpty
    }

    func matchingRules(_ relative: String, by patterns: [String]) -> [String] {
        let path = home.path + "/" + relative
        return patterns.filter { $0 == "/" || fnmatch($0, path, FNM_CASEFOLD | FNM_LEADING_DIR) == 0 }
    }

    func withDirectory(_ relative: String, _ body: (Int32, stat) throws -> Void) throws {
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

    func candidate(_ kind: Kind, parent: String, name: String, fd: Int32, directory: stat,
                           cutoff: Int, rules: [String], volume: Volume, manual: Bool = false, gradle: GradleEntry? = nil) -> Item? {
        var s = stat()
        guard kind.matches(name), fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0,
              s.st_mode & S_IFMT == S_IFREG, s.st_uid == getuid(), s.st_dev == directory.st_dev,
              s.st_nlink == 1, s.st_flags == 0, s.st_blocks > 0, s.st_size > 0,
              max(s.st_mtimespec.tv_sec, s.st_ctimespec.tv_sec) < cutoff,
              (kind == .gradle || kind.standalone || s.st_atimespec.tv_sec < cutoff) else { return nil }
        let matches = gradle?.rules ?? matchingRules(parent + "/" + name, by: rules)
        if kind == .gradle {
            guard manual, let gradle, gradle.store.base == home, parent == GradleStore.folder else { return nil }
        } else if !matches.isEmpty || (kind.standalone && cutoff != Int.max) {
            guard manual, volume.local, volume.id != nil,
                  verifiedCache(kind, parent: parent, name: name, fd: fd, info: s) else { return nil }
        }
        return Item(kind: kind, parent: parent, name: name, bytes: s.st_blocks * 512, base: home, volume: volume,
                    matchedRules: matches, gradle: gradle, directoryID: directory.st_ino, device: s.st_dev, inode: s.st_ino, size: s.st_size,
                    changed: s.st_ctimespec.tv_sec, nanos: s.st_ctimespec.tv_nsec)
    }

    // One process-table walk per batch. Include the working directory as a positive
    // control: lsof exits with 1 even when just one requested file isn't open.
    private func busyInodes(_ items: ArraySlice<Item>, deadline: ContinuousClock.Instant? = nil) throws -> Set<ino_t> {
        // Also watch project roots, for example a running build with its cwd there.
        var roots = [String: ino_t]()
        for item in items where item.kind.project && roots[item.base.path] == nil {
            var info = stat()
            guard lstat(item.base.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadUnknown) }
            roots[item.base.path] = info.st_ino
        }
        for item in items {
            if let store = item.gradle?.store {
                let lock = store.base.path + "/" + GradleStore.folder + "/" + GradleStore.lock
                roots[lock] = store.lockID
            }
        }
        var base = stat()
        guard lstat(home.path, &base) == 0 else { throw CocoaError(.fileReadUnknown) }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.currentDirectoryURL = home
        process.arguments = ["-nP", "-Fi", "--", "."] + items.map(\.path) + roots.keys.sorted()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        process.qualityOfService = .utility
        // Never wait indefinitely on a process-table walk. An incomplete or
        // oversized response fails closed, just like a missing positive control.
        let data = try MolePreview.readProbe(process, pipe: output, deadline: deadline,
                                             timeout: 4, statuses: [0, 1])
        guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadUnknown) }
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
        for item in items {
            if let store = item.gradle?.store, busy.contains(store.lockID) { busy.insert(item.inode) }
            if let root = roots[item.base.path], busy.contains(root) { busy.insert(item.inode) }
        }
        return busy
    }

    private func batches(_ items: [Item]) -> [ArraySlice<Item>] {
        stride(from: 0, to: items.count, by: 128).map { items[$0..<min($0 + 128, items.count)] }
    }

    func deepScan(includeExternal: Bool = false) throws -> Plan {
        _ = try protections()
        let preview = try MolePreview.run(includeExternal: includeExternal)
        return try scan(mole: preview, includeExternal: includeExternal)
    }

    func quickScan(now: Date = Date(), budget: Duration = .seconds(8)) throws -> Plan {
        try collect(now: now, mole: nil, includeExternal: false, deadline: .now.advanced(by: budget))
    }

    /// An explicit request, independent of Mole and of the dashboard's internal snapshot.
    func externalScan(now: Date = Date(), budget: Duration = .seconds(35)) throws -> Plan {
        try collect(now: now, mole: nil, includeExternal: true, deadline: .now.advanced(by: budget))
    }

    func scan(now: Date = Date(), mole: MolePreview? = nil, includeExternal: Bool = false) throws -> Plan {
        try collect(now: now, mole: mole, includeExternal: includeExternal && mole != nil, deadline: nil)
    }

    private func collect(now: Date, mole: MolePreview?, includeExternal: Bool,
                         deadline: ContinuousClock.Instant?) throws -> Plan {
        try Task.checkCancellation()
        let externalOnly = includeExternal && mole == nil
        let quick = deadline != nil && !externalOnly
        func outOfTime() -> Bool { deadline.map { .now >= $0 } ?? false }
        var limited = false
        let rules = try protections()
        var items = [Item](), unavailable = Set<Kind>(), excluded = Set<Kind>()
        let limit = 512
        let targets = Set(mole?.entries.map(\.relative) ?? [])
        var seen = Set<ino_t>()
        let volume = Volume(home)
        guard !quick || (volume.local && !volume.external && volume.id != nil) else { throw CocoaError(.fileReadNoPermission) }
        var remaining = 32_768
        fixed: for kind in Kind.allCases where !externalOnly && !kind.project && kind != .gradle {
            if outOfTime() { limited = true; break }
            if items.count == limit { break }
            try Task.checkCancellation()
            let root = kind.directory
            // Only StatPeek's fixed roots can be opened. A directory hint
            // never grants recursive access or authorizes an arbitrary child.
            if kind.requiresMole && !targets.contains(root) && !targets.contains(where: { $0.hasPrefix(root + "/") }) {
                continue
            }
            if protected(root, by: rules) {
                excluded.insert(kind)
                guard mole != nil && kind == .go else { continue }
            }
            do {
                // Go uses fixed hexadecimal shards. Never follow arbitrary subdirectories.
                let folders = kind == .go ? (0...255).map { root + String(format: "/%02x", $0) } : [root]
                for parent in folders {
                    if items.count == limit { break }
                    if outOfTime() || remaining == 0 { limited = true; break fixed }
                    try Task.checkCancellation()
                    try withDirectory(parent) { fd, directory in
                        let copy = dup(fd)
                        guard copy >= 0 else { throw CocoaError(.fileReadUnknown) }
                        guard let stream = fdopendir(copy) else { close(copy); throw CocoaError(.fileReadUnknown) }
                        defer { closedir(stream) }
                        while items.count < limit {
                            try Task.checkCancellation()
                            if mole == nil {
                                guard remaining > 0, !outOfTime() else { limited = true; break }
                                remaining -= 1
                            }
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
                                                    cutoff: Int(now.timeIntervalSince1970) - Self.minimumAge, rules: rules, volume: volume, manual: mole != nil),
                               seen.insert(item.inode).inserted {
                                items.append(item)
                            }
                        }
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { unavailable.insert(kind); items.removeAll { $0.kind == kind } }
        }
        var notes = [Note]()
        limited = limited || items.count == limit
        if externalOnly, let deadline {
            try inspectStorage(nil, now: now, rules: rules, items: &items, notes: &notes, limited: &limited,
                               includeExternal: true, scanGradle: false, deadline: deadline)
            if !outOfTime(), let store = GradleStore(home: home), store.volume.external {
                try inspectGradle(now: now, rules: rules, items: &items, notes: &notes, limited: &limited,
                                  expected: store, deadline: deadline)
            }
            limited = limited || outOfTime()
        } else if let deadline {
            try inspectStorage(nil, now: now, rules: rules, items: &items, notes: &notes, limited: &limited,
                               includeExternal: false, scanGradle: false, deadline: deadline)
        } else if let mole {
            var link = stat()
            let homeGradle = lstat(home.path + "/.gradle", &link) == 0 && link.st_mode & S_IFMT == S_IFDIR
            let scanGradle = includeExternal || (homeGradle && !volume.external)
            try inspectStorage(mole, now: now, rules: rules, items: &items, notes: &notes, limited: &limited,
                               includeExternal: includeExternal, scanGradle: scanGradle, deadline: .now.advanced(by: .seconds(45)))
            if scanGradle {
                try inspectGradle(now: now, rules: rules, items: &items, notes: &notes, limited: &limited)
            }
        }
        var idle = [Item]()
        for batch in batches(items) {
            try Task.checkCancellation()
            if outOfTime() { limited = true; break }
            do {
                let busy = try busyInodes(batch, deadline: deadline)
                for item in batch {
                    if busy.contains(item.inode) { notes.append(Note(item, item.gradle != nil ? "归档或构建缓存锁正在使用。" : item.kind.project ? "项目目录或缓存文件正在使用。" : "文件正在使用。")) }
                    else { idle.append(item) }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                unavailable.formUnion(batch.map(\.kind))
            }
        }
        if mole != nil {
            for kind in Kind.allCases where !kind.project && (unavailable.contains(kind) || excluded.contains(kind)) && !idle.contains(where: { $0.kind == kind }) {
                let url = home.appendingPathComponent(kind.directory).resolvingSymlinksInPath()
                notes.append(Note(kind.rawValue, url, unavailable.contains(kind) ? "未测得" : "已保护", kind.effect))
            }
        }
        try Task.checkCancellation()
        idle.sort { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }
        return Plan(items: idle.filter { !unavailable.contains($0.kind) && (externalOnly ? $0.volume.external : includeExternal || !$0.volume.external) }, unavailable: unavailable,
                    protected: excluded, limited: limited, mole: mole, notes: notes.filter { externalOnly ? $0.volume.external : includeExternal || !$0.volume.external },
                    includesExternal: includeExternal, quick: quick)
    }

    func apply(_ plan: Plan, now: Date = Date(),
               remove: (Int32, String, Int32) -> Int32 = { unlinkat($0, $1, $2) }) -> SpaceCleanup.DiskOutcome {
        guard plan.selectionConfirmed, !plan.expired, !plan.items.isEmpty,
              Set(plan.items.map(\.device)).count == 1 else { return .failed }
        var removed = 0
        for batch in batches(plan.items) {
            guard !Task.isCancelled, !plan.expired else { break }
            guard let rules = try? protections() else { return removed == 0 ? .failed : .skipped(plan.items.count - removed) }
            let allowed = approvedProjects(batch, rules: rules)
            guard let busy = try? busyInodes(batch), (try? protections()) == rules else { break }
            for item in batch where !busy.contains(item.inode) && !CodexLibrary.contains(item.base.path) {
                guard !Task.isCancelled, !plan.expired else { break }
                let engine = DiskCleanup(home: item.base)
                if item.kind.project {
                    guard allowed.contains(item.path), engine.projectFileValid(item.kind, parent: item.parent, name: item.name) else { continue }
                } else if let entry = item.gradle {
                    guard GradleStore(home: home) == entry.store,
                          gradleRules(entry.store, name: item.name, rules: rules) == entry.rules else { continue }
                } else if item.base != home { continue }
                guard Volume(item.base) == item.volume else { continue }
                try? engine.withDirectory(item.parent) { fd, directory in
                    var flags: Int32 = 0
                    if #available(macOS 26, *) {
                        flags = AT_NODELETEBUSY
                    } else {
                        var pid: pid_t = 0
                        let path = item.path
                        guard proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, 0, &pid,
                                               Int32(MemoryLayout<pid_t>.size)) == 0 else { return }
                    }
                    let age = item.gradle != nil || item.kind.standalone ? Self.cacheQuietPeriod : Self.minimumAge
                    func unchanged() -> Bool {
                        engine.candidate(item.kind, parent: item.parent, name: item.name, fd: fd, directory: directory,
                                         cutoff: Int(now.timeIntervalSince1970) - age, rules: rules, volume: item.volume,
                                         manual: plan.source != .panel, gradle: item.gradle) == item
                    }
                    guard unchanged() else { return }
                    func finish() {
                        var current = stat()
                        guard !plan.expired, !Task.isCancelled, (try? protections()) == rules, unchanged(),
                              !item.volume.external || Volume(item.base) == item.volume,
                              fstatat(fd, item.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                              current.st_dev == item.device, current.st_ino == item.inode, current.st_nlink == 1,
                              current.st_ctimespec.tv_sec == item.changed, current.st_ctimespec.tv_nsec == item.nanos
                        else { return }
                        if remove(fd, item.name, flags) == 0 { removed += 1 }
                    }
                    if let entry = item.gradle {
                        guard GradleArchive.check(directory: fd, name: item.name) == .assets(entry.task, entry.version),
                              GradleStore(home: home) == entry.store else { return }
                        entry.store.whileIdle(directory: fd, finish)
                    } else { finish() }
                }
            }
        }
        return removed == plan.items.count ? .completed : .skipped(plan.items.count - removed)
    }
}
