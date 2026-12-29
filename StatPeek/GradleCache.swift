import Darwin
import Foundation
import zlib

extension DiskCleanup {
    struct GradleStore: Equatable, Sendable {
        static let folder = "caches/build-cache-1"
        static let lock = "build-cache-1.lock"
        let base: URL
        let volume: Volume
        let aliasID: ino_t
        let aliasChange: timespec
        let rootID: ino_t
        let lockID: ino_t

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.base == rhs.base && lhs.volume == rhs.volume && lhs.aliasID == rhs.aliasID &&
            lhs.aliasChange.tv_sec == rhs.aliasChange.tv_sec && lhs.aliasChange.tv_nsec == rhs.aliasChange.tv_nsec &&
            lhs.rootID == rhs.rootID && lhs.lockID == rhs.lockID
        }

        // Accept only the user's .gradle itself or a single absolute link to
        // a physical .gradle on a mounted local external volume. No child links.
        init?(home: URL) {
            let alias = home.path + "/.gradle"
            var info = stat(), root = stat(), lock = stat()
            guard lstat(alias, &info) == 0, info.st_uid == getuid() else { return nil }
            let redirected = info.st_mode & S_IFMT == S_IFLNK
            let path: String
            if redirected {
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: alias),
                      target.hasPrefix("/Volumes/"), target.hasSuffix("/.gradle"),
                      !target.contains("//"), !target.split(separator: "/").contains(where: { $0 == "." || $0 == ".." || DiskCleanup.sensitive(String($0)) })
                else { return nil }
                path = target
            } else { path = alias }
            guard !CodexLibrary.contains(path) else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let volume = Volume(url)
            guard volume.local, volume.id != nil, !redirected || volume.external,
                  !redirected || (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume?.path.hasPrefix("/Volumes/") == true,
                  lstat(path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR, root.st_uid == getuid(), root.st_mode & 0o022 == 0
            else { return nil }
            let fd = open(path + "/" + Self.folder, O_DIRECTORY | O_NOFOLLOW_ANY | O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard fstatat(fd, Self.lock, &lock, AT_SYMLINK_NOFOLLOW) == 0,
                  lock.st_mode & S_IFMT == S_IFREG, lock.st_uid == getuid(), lock.st_nlink == 1,
                  lock.st_dev == root.st_dev else { return nil }
            self.base = url
            self.volume = volume
            aliasID = info.st_ino
            aliasChange = info.st_ctimespec
            rootID = root.st_ino
            lockID = lock.st_ino
        }

        // An existing exclusive cache writer must win. Never create or write a lock file.
        func whileIdle(directory: Int32, _ body: () -> Void) {
            let fd = openat(directory, Self.lock, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var info = stat(), lock = flock()
            lock.l_type = Int16(F_RDLCK)
            lock.l_whence = Int16(SEEK_SET)
            guard fstat(fd, &info) == 0, info.st_ino == lockID, info.st_nlink == 1,
                  fcntl(fd, F_SETLK, &lock) == 0 else { return }
            body()
        }
    }

    struct GradleEntry: Equatable, Sendable {
        let store: GradleStore
        let task: String
        let version: String
        let rules: [String]
    }
}

/// Read the gzip/tar stream without extraction. Restrict the exception to
/// Android asset compression outputs. Reject unknown records and sensitive paths.
enum GradleArchive {
    enum Result: Equatable {
        case assets(String, String), sensitive, other
    }

    static func inspect(_ fd: Int32, key: String) -> Result {
        var header = [UInt8](repeating: 0, count: 512)
        guard pread(fd, &header, 3, 0) == 3, header.prefix(3).elementsEqual([31, 139, 8]) else { return .other }
        let copy = dup(fd)
        guard copy >= 0 else { return .other }
        guard let stream = gzdopen(copy, "rb") else { close(copy); return .other }
        defer { gzclose(stream) }
        var remaining = 512 * 1024 * 1024
        var scratch = [UInt8](repeating: 0, count: 65536)
        func read(_ size: Int, into bytes: inout [UInt8]) -> Bool {
            guard !Task.isCancelled, size <= remaining, size <= bytes.count else { return false }
            remaining -= size
            return bytes.withUnsafeMutableBytes { gzread(stream, $0.baseAddress, UInt32(size)) == size }
        }
        func text(_ range: Range<Int>) -> String {
            String(decoding: header[range].prefix { $0 != 0 }, as: UTF8.self)
        }
        var identity: (String, String)?
        var extendedPath: String?
        var count = 0
        for _ in 0..<8192 {
            guard read(512, into: &header) else { return .other }
            if header.allSatisfy({ $0 == 0 }) {
                guard let (task, version) = identity, count > 0, extendedPath == nil,
                      read(512, into: &header), header.allSatisfy({ $0 == 0 }) else { return .other }
                let tail = gzread(stream, &header, 512)
                guard tail == 0, gzeof(stream) != 0 else { return .other }
                return .assets(task, version)
            }
            guard text(257..<263) == "ustar",
                  let checksum = Int(text(148..<156).trimmingCharacters(in: .whitespaces), radix: 8),
                  let size = Int(text(124..<136).trimmingCharacters(in: .whitespaces), radix: 8),
                  size >= 0, size <= remaining else { return .other }
            let type = header[156]
            for i in 148..<156 { header[i] = 32 }
            guard header.reduce(0, { $0 + Int($1) }) == checksum else { return .other }
            let padded = (size + 511) / 512 * 512
            if type == 120 { // POSIX extended header
                guard extendedPath == nil, size <= 4096, read(padded, into: &scratch),
                      let fields = String(bytes: scratch.prefix(size), encoding: .utf8) else { return .other }
                for field in fields.split(separator: "\n") {
                    let parts = field.split(separator: " ", maxSplits: 1)
                    guard parts.count == 2, Int(parts[0]) == field.utf8.count + 1 else { return .other }
                    if parts[1].hasPrefix("path="), extendedPath == nil { extendedPath = String(parts[1].dropFirst(5)) }
                    else if !parts[1].hasPrefix("mtime=") { return .other }
                }
                continue
            }
            let path = extendedPath ?? text(0..<100)
            extendedPath = nil
            guard !path.contains(".."), !path.contains("\\"), text(345..<500).isEmpty else { return .other }
            if identity == nil {
                guard path == "METADATA", type == 48, size <= 4096, read(padded, into: &scratch),
                      let meta = String(bytes: scratch.prefix(size), encoding: .utf8) else { return .other }
                var values = [String: String]()
                for line in meta.split(whereSeparator: \.isNewline) {
                    let pair = line.split(separator: "=", maxSplits: 1)
                    guard pair.count == 2 else { continue }
                    guard values.updateValue(String(pair[1]), forKey: String(pair[0])) == nil else { return .other }
                }
                guard values["buildCacheKey"] == key, values["type"] == "org.gradle.api.internal.tasks.execution.TaskExecution",
                      let version = values["gradleVersion"], version.range(of: #"^[0-9]+(\.[0-9]+){1,2}\z"#, options: .regularExpression) != nil,
                      let task = values["identity"]?.replacingOccurrences(of: "\\:", with: ":"),
                      task.range(of: #"^:app:compress[A-Za-z0-9]{1,60}Assets\z"#, options: .regularExpression) != nil
                else { return .other }
                identity = (task, version)
                continue
            }
            if type == 53, size == 0, path == "tree-outputDir/" || path.hasPrefix("tree-outputDir/assets/") { continue }
            guard type == 48, path.hasPrefix("tree-outputDir/assets/"), path.hasSuffix(".jar") else { return .other }
            let lower = path.lowercased()
            if [".pem", ".key.", ".jks", ".p12", ".keystore", ".cer.", ".mobileprovision", ".dsym", ".symbols",
                ".swift.", ".dart.", ".java.", ".kt.", ".apk.", ".aab.", "_codesignature"].contains(where: lower.contains) {
                return .sensitive
            }
            count += 1
            var left = padded
            while left > 0 {
                let step = min(left, scratch.count)
                guard read(step, into: &scratch) else { return .other }
                left -= step
            }
        }
        return .other
    }
}

extension GradleArchive {
    static func check(directory: Int32, name: String) -> Result {
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .other }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_flags == 0, info.st_size <= 512 * 1024 * 1024 else { return .other }
        return inspect(fd, key: name)
    }
}

extension DiskCleanup {
    func gradleRules(_ store: GradleStore, name: String, rules: [String]) -> [String] {
        let relative = GradleStore.folder + "/" + name
        let logical = matchingRules(".gradle/" + relative, by: rules)
        guard store.base.path != home.path + "/.gradle" else { return logical }
        return logical + DiskCleanup(home: store.base).matchingRules(relative, by: rules)
    }

    func inspectGradle(now: Date, rules: [String], items: inout [Item], notes: inout [Note], limited: inout Bool,
                       expected: GradleStore? = nil, deadline budget: ContinuousClock.Instant? = nil) throws {
        guard let store = GradleStore(home: home) else { return }
        if let expected, expected != store { limited = true; return }
        let engine = DiskCleanup(home: store.base)
        let folder = GradleStore.folder
        let url = store.base.appendingPathComponent(folder)
        let end = ContinuousClock.now.advanced(by: .seconds(25))
        let deadline = min(end, budget ?? end)
        let cutoff = Int(now.timeIntervalSince1970) - Self.cacheQuietPeriod
        var pending = [Item](), held = [Note]()
        do {
            try engine.withDirectory(folder) { fd, directory in
                var idle = false
                store.whileIdle(directory: fd) { idle = true }
                guard idle else {
                    notes.append(Note("Gradle 构建缓存", url, "使用中", "无法取得共享读锁，本轮跳过。"))
                    return
                }
                let files = try FileManager.default.contentsOfDirectory(atPath: url.path)
                if files.count > 8192 { limited = true }
                for name in files.sorted().prefix(8192) where Kind.gradle.matches(name) {
                    try Task.checkCancellation()
                    guard .now < deadline, items.count + pending.count < 512 else { limited = true; break }
                    var info = stat()
                    guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                          max(info.st_mtimespec.tv_sec, info.st_ctimespec.tv_sec) < cutoff,
                          info.st_mode & S_IFMT == S_IFREG, info.st_dev == directory.st_dev else { continue }
                    let result = GradleArchive.check(directory: fd, name: name)
                    guard case let .assets(task, version) = result else {
                        if result == .sensitive && held.count < 12 {
                            held.append(Note("Gradle · 保留资源包", url.appendingPathComponent(name),
                                             DiskFormatter.format(bytes: info.st_blocks * 512) + "B",
                                             "包含证书、源码或符号等受保护资源。"))
                        }
                        continue
                    }
                    let entry = GradleEntry(store: store, task: task, version: version,
                                            rules: gradleRules(store, name: name, rules: rules))
                    guard let item = engine.candidate(.gradle, parent: folder, name: name, fd: fd, directory: directory,
                                                      cutoff: cutoff, rules: rules, volume: store.volume, manual: true, gradle: entry),
                          item.inode == info.st_ino, item.changed == info.st_ctimespec.tv_sec,
                          item.nanos == info.st_ctimespec.tv_nsec else { continue }
                    pending.append(item)
                }
            }
            try Task.checkCancellation()
            guard GradleStore(home: home) == store else { limited = true; return }
            items += pending
            notes += held
        } catch is CancellationError { throw CancellationError() }
        catch { limited = true }
    }
}
