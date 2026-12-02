import Darwin
import Foundation

enum DisposableFiles {
    enum Kind {
        case helpIndex, diagnostic, rotatedLog, temporary

        var retentionDays: Int {
            switch self {
            case .helpIndex, .temporary: 7
            case .diagnostic, .rotatedLog: 30
            }
        }

        func matches(_ name: String) -> Bool {
            switch self {
            case .helpIndex: return name.hasSuffix(".cshelpindex")
            case .diagnostic: return [".ips", ".crash", ".spin", ".hang"].contains { name.hasSuffix($0) }
            case .rotatedLog:
                return name.hasSuffix(".prev.log") || name.range(of: #"\.log\.(?:[0-9]+(?:\.gz)?|gz)$"#,
                                                                 options: .regularExpression) != nil
            case .temporary: return name.hasSuffix(".tmp")
            }
        }
    }

    struct Tally {
        var removed = 0
        var failed = 0
    }

    static func clean() -> Tally {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        var roots: [(URL, Kind)] = [
            (library.appendingPathComponent("Caches/com.apple.helpd/Generated"), .helpIndex),
            (library.appendingPathComponent("Logs/DiagnosticReports"), .diagnostic),
            (library.appendingPathComponent("Logs/DiagnosticReports/Retired"), .diagnostic),
            (library.appendingPathComponent("Logs/CoreSimulator"), .rotatedLog)
        ]
        // Ask Darwin for the user-specific temp directory, independent of TMPDIR overrides.
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count)
        if length > 1, length <= path.count {
            let temp = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
            let canonical = temp.path.hasPrefix("/var/folders/") ? URL(fileURLWithPath: "/private" + temp.path) : temp
            roots.append((canonical, .temporary))
        }
        let now = Date()
        var total = Tally()
        for (root, kind) in roots {
            let result = clean(root: root, kind: kind, now: now)
            total.removed += result.removed
            total.failed += result.failed
        }
        return total
    }

    private struct Candidate {
        let url: URL
        let parent: String
        let info: stat

        // A skipped or replaced entry returns nil. Otherwise return the unlink errno (0 on success).
        func removeIfUnchanged(at fd: Int32, cutoff: Int, flags: Int32) -> Int32? {
            let name = url.lastPathComponent
            var current = stat()
            guard fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_ino == info.st_ino, current.st_dev == info.st_dev,
                  current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec,
                  current.st_atimespec.tv_sec < cutoff else { return nil }
            return unlinkat(fd, name, flags) == 0 ? 0 : errno
        }
    }

    // lsof exits with 1 when any requested path has no open descriptor. Include
    // its working directory and require that inode in the output as a positive
    // control. Diagnostics or malformed output fall back to the per-file query.
    private static func busyInodes(in candidates: [Candidate], root: URL, rootInode: ino_t) -> Set<ino_t>? {
        guard candidates.count >= 4 else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.currentDirectoryURL = root
        process.arguments = ["-nP", "-Fi", "--", "."] + candidates.map { $0.url.path }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, [0, 1].contains(process.terminationStatus),
              let fields = String(data: data, encoding: .utf8) else { return nil }
        var busy = Set<ino_t>()
        for field in fields.split(separator: "\n") {
            switch field.first {
            case "i":
                guard let inode = ino_t(field.dropFirst()) else { return nil }
                busy.insert(inode)
            case "p", "f": continue
            default: return nil
            }
        }
        return busy.contains(rootInode) ? busy : nil
    }

    private static func references(to url: URL) -> Int32 {
        var pid: pid_t = 0
        return proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, url.path, 0, &pid, Int32(MemoryLayout<pid_t>.size))
    }

    static func clean(root: URL, kind: Kind, now: Date) -> Tally {
        var tally = Tally()
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let rootFD = open(root.path, flags)
        guard rootFD >= 0 else {
            if errno != ENOENT { tally.failed += 1 }
            return tally
        }
        defer { close(rootFD) }
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0, rootInfo.st_uid == getuid() else {
            tally.failed += 1
            return tally
        }
        let cutoff = Int(now.timeIntervalSince1970) - kind.retentionDays * 86_400
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if kind == .temporary || kind == .diagnostic { options.insert(.skipsSubdirectoryDescendants) }
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: options,
            errorHandler: { _, _ in tally.failed += 1; return true }) else {
            tally.failed += 1
            return tally
        }
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var fs = statfs()
        var useGuardedUnlink = false
        if #available(macOS 26, *), fstatfs(rootFD, &fs) == 0 {
            useGuardedUnlink = withUnsafeBytes(of: &fs.f_fstypename) { $0.starts(with: "apfs\0".utf8) }
        }
        var batch = [Candidate]()
        func removeBatch() {
            let busy = useGuardedUnlink ? busyInodes(in: batch, root: root, rootInode: rootInfo.st_ino) : nil
            for item in batch {
                if busy?.contains(item.info.st_ino) == true { continue }
                let fd = openat(rootFD, item.parent, flags)
                guard fd >= 0 else { tally.failed += 1; continue }
                defer { close(fd) }

                var error: Int32?
                if useGuardedUnlink, busy != nil {
                    error = item.removeIfUnchanged(at: fd, cutoff: cutoff, flags: AT_NODELETEBUSY)
                    if error == EINVAL || error == ENOTSUP { useGuardedUnlink = false }
                }
                if !useGuardedUnlink || busy == nil {
                    let count = references(to: item.url)
                    if count < 0 { tally.failed += 1 }
                    guard count == 0 else { continue }
                    error = item.removeIfUnchanged(at: fd, cutoff: cutoff, flags: 0)
                }
                if error == 0 { tally.removed += 1 }
                else if let error, error != EBUSY && error != ENOENT { tally.failed += 1 }
            }
            batch.removeAll(keepingCapacity: true)
        }
        for case let file as URL in files {
            let name = file.lastPathComponent
            guard kind.matches(name), file.path.hasPrefix(prefix) else { continue }
            let relative = String(file.path.dropFirst(prefix.count))
            let parent = (relative as NSString).deletingLastPathComponent
            let fd = openat(rootFD, parent.isEmpty ? "." : parent, flags)
            guard fd >= 0 else { tally.failed += 1; continue }
            defer { close(fd) }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  info.st_dev == rootInfo.st_dev, info.st_nlink == 1,
                  max(info.st_mtimespec.tv_sec, info.st_atimespec.tv_sec) < cutoff else { continue }
            batch.append(Candidate(url: file, parent: parent.isEmpty ? "." : parent, info: info))
            if batch.count == 64 { removeBatch() }
        }
        if !batch.isEmpty { removeBatch() }
        return tally
    }
}
