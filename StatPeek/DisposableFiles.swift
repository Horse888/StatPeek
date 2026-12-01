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
            var pid: pid_t = 0
            let references = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, file.path, 0, &pid, Int32(MemoryLayout.size(ofValue: pid)))
            guard references == 0 else { if references < 0 { tally.failed += 1 }; continue }
            // Recheck the directory entry after the process scan. Never recursively remove any entry.
            var current = stat()
            guard fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_ino == info.st_ino, current.st_dev == info.st_dev,
                  current.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec,
                  current.st_atimespec.tv_sec < cutoff else { continue }
            if unlinkat(fd, name, 0) == 0 { tally.removed += 1 } else { tally.failed += 1 }
        }
        return tally
    }
}
