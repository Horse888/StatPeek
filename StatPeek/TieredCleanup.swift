import Darwin
import Foundation

extension DiskCleanup {
    enum CodexLibrary: String, CaseIterable {
        case visualizations = ".codex/visualizations"
        case documents = "Documents/Codex"
        case generated = ".codex/generated_images"

        var title: String {
            switch self {
            case .visualizations: "Codex 可视化资料"
            case .documents: "Codex 文稿"
            case .generated: "Codex 生成图片"
            }
        }

        private static let paths = allCases.map { "/" + $0.rawValue.lowercased() + "/" }

        /// Guard the directory even if its volume is offline or an enclosing
        /// folder was configured as a project root. Do not match CodexDemo.
        static func contains(_ path: String) -> Bool {
            let lower = path.lowercased()
            guard lower.contains("codex") else { return false }
            let standard = "/" + lower.split(separator: "/").filter { $0 != "." }.joined(separator: "/") + "/"
            return paths.contains { standard.contains($0) }
        }
    }

    struct Volume: Sendable, Equatable {
        let external: Bool
        let id: String?
        let local: Bool
        let mount: String?

        init(_ url: URL) {
            // Rebuild the URL to avoid reusing resource values cached before a detach.
            let values = try? URL(fileURLWithPath: url.path, isDirectory: true).resourceValues(
                forKeys: [.volumeIsInternalKey, .volumeUUIDStringKey, .volumeIsLocalKey, .volumeURLKey])
            mount = values?.volume?.path
            let underVolumes = url.path.hasPrefix("/Volumes/")
            let mounted = mount.map { url.path == $0 || url.path.hasPrefix($0 + "/") } == true
            // A directory left behind in /Volumes on the boot disk is not a mounted target.
            let validMount = !underVolumes || (mounted && mount?.hasPrefix("/Volumes/") == true)
            external = values?.volumeIsInternal == false || underVolumes ||
                (values?.volumeIsInternal == nil && mounted && mount.map(CodexLibrary.contains) == true)
            id = values?.volumeUUIDString
            local = values?.volumeIsLocal == true && validMount
        }
    }

    struct Note: Sendable {
        var group = "保留 · 占用不累加"
        var isMediaLibrary = false
        let title: String
        let path: String
        let amount: String
        let reason: String
        let volume: Volume

        init(_ title: String, _ url: URL, _ amount: String, _ reason: String) {
            self.title = title
            path = url.path
            self.amount = amount
            self.reason = reason
            volume = Volume(url)
        }

        init(_ item: Item, _ reason: String) {
            self.init(item.kind.rawValue, URL(fileURLWithPath: item.path),
                      DiskFormatter.format(bytes: item.bytes) + "B", reason)
            group = item.kind.needsReview ? "需复核 · 暂不可选" : "可重建 · 暂不可选"
        }
    }

    /// A dedicated APFS volume has its own usage even though free space is
    /// shared by the entire container. Read it once, without walking media.
    private func mountedMediaNote(_ library: CodexLibrary, homeID: String) throws -> Note? {
        let media = home.appendingPathComponent(library.rawValue, isDirectory: true)
        let volume = Volume(media)
        guard volume.local, volume.external, volume.id != nil, volume.id != homeID,
              volume.mount == media.path else { return nil }
        let fd = open(media.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        var root = stat(), parent = stat(), fs = statfs()
        guard fstat(fd, &root) == 0, root.st_uid == getuid(), root.st_mode & 0o722 == 0o700,
              root.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0,
              lstat(home.path, &parent) == 0, root.st_dev != parent.st_dev, fstatfs(fd, &fs) == 0
        else { throw CocoaError(.fileReadUnknown) }
        let format = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard format == "apfs" else { return nil }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
        attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_SPACEUSED)
        let offset = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
        var data = [UInt8](repeating: 0, count: offset + MemoryLayout<off_t>.size)
        let used = data.withUnsafeMutableBytes { bytes -> Int64? in
            guard fgetattrlist(fd, &attributes, bytes.baseAddress, bytes.count, 0) == 0,
                  bytes.loadUnaligned(as: UInt32.self) == bytes.count,
                  bytes.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self).volattr & UInt32(ATTR_VOL_SPACEUSED) != 0
            else { return nil }
            return bytes.loadUnaligned(fromByteOffset: offset, as: off_t.self)
        }
        let reason = library == .generated ? "保留生成图片，不参与每日维护。" :
            "保留资料。设置中的每日维护可对相同截图做 APFS 去重，保留原路径。"
        var note = Note(library.title, media, used.flatMap { $0 > 0 ? DiskFormatter.format(bytes: $0) + "B" : nil } ?? "未测得", reason)
        var current = stat()
        guard note.volume == volume, lstat(media.path, &current) == 0,
              current.st_dev == root.st_dev, current.st_ino == root.st_ino else { throw CocoaError(.fileReadUnknown) }
        note.group = "资料卷占用 · 保留原件"
        note.isMediaLibrary = true
        return note
    }

    // No file contents or commands from the project are executed.
    private func output(_ executable: String, _ arguments: [String]) throws -> String {
        let command = Process(), pipe = Pipe()
        command.executableURL = URL(fileURLWithPath: executable)
        command.arguments = arguments
        command.standardInput = FileHandle.nullDevice
        command.standardOutput = pipe
        command.standardError = FileHandle.nullDevice
        command.qualityOfService = .utility
        command.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_OPTIONAL_LOCKS": "0",
                               "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_CONFIG_NOSYSTEM": "1",
                               "GIT_CONFIG_GLOBAL": "/dev/null"]
        let data = try MolePreview.readProbe(command, pipe: pipe, deadline: probeDeadline, timeout: 12)
        guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadUnknown) }
        return text
    }

    private func git(_ arguments: [String]) throws -> String {
        let paths = ["/Applications/Xcode.app/Contents/Developer/usr/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git"]
        guard let path = paths.first(where: FileManager.default.isExecutableFile(atPath:)) else { throw CocoaError(.fileNoSuchFile) }
        let profile = """
        (version 1)(allow default)(deny network*)(deny file-write*)
        (allow file-write* (literal "/dev/null"))
        (deny process-exec (require-not (literal "\(path)")))
        """
        return try output("/usr/bin/sandbox-exec", ["-p", profile,
             path, "--literal-pathspecs", "-C", home.path, "-c", "core.fsmonitor=false",
             "-c", "core.hooksPath=/dev/null", "-c", "core.untrackedCache=false"] + arguments)
    }

    private func isPlain(_ path: String, directory: Bool) -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_uid == getuid()
            && info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG)
    }

    static func sensitive(_ name: String) -> Bool {
        let lower = name.lowercased()
        return [".app", ".dsym", ".xcarchive", ".framework", ".bundle", ".appex"].contains(where: lower.hasSuffix)
            || ["_codesignature", "dsyms", "signing", "release-artifacts", "android-delivery"].contains(lower)
    }

    // Bound the read itself, including unrelated names in large directories.
    // Open the final path without following links in any component.
    private func names(in path: String, limit: Int, limited: inout Bool,
                       directoriesOnly: Bool = false) -> [String] {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno != ENOENT { limited = true }
            return []
        }
        var info = stat(), root = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), lstat(home.path, &root) == 0,
              info.st_dev == root.st_dev, let stream = fdopendir(fd) else {
            close(fd)
            limited = true
            return []
        }
        defer { closedir(stream) }
        var result = [String]()
        for _ in 0..<limit {
            if Task.isCancelled { return [] }
            errno = 0
            guard let next = readdir(stream) else {
                if errno != 0 { limited = true }
                return result.sorted()
            }
            let entry = next.pointee
            if directoriesOnly && entry.d_type != DT_DIR && entry.d_type != DT_UNKNOWN { continue }
            guard let name = withUnsafeBytes(of: entry.d_name, {
                String(bytes: $0.prefix(Int(entry.d_namlen)), encoding: .utf8)
            }), name != ".", name != ".." else { continue }
            result.append(name)
        }
        limited = true
        return result.sorted()
    }

    private func directories(_ url: URL, limited: inout Bool) -> [URL] {
        let entries = names(in: url.path, limit: 2048, limited: &limited, directoriesOnly: true)
        if entries.count > 512 { limited = true }
        return entries.prefix(512).compactMap { name in
            guard !name.hasPrefix("."), !Self.sensitive(name),
                  !["build", "node_modules", "Pods", "dist", "vendor", "Library"].contains(name),
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let child = url.appendingPathComponent(name, isDirectory: true)
            guard !CodexLibrary.contains(child.path), isPlain(child.path, directory: true) else { return nil }
            return child
        }
    }

    private func roots(includeExternal: Bool = true, externalOnly: Bool = false) throws -> [URL] {
        var paths = try configuration("purge_paths")
        var info = stat()
        if paths.isEmpty, lstat(home.path + "/.config/mole/purge_paths", &info) != 0, errno == ENOENT {
            paths = ["Developer", "Projects", "Code"].map { home.path + "/" + $0 }
        }
        return paths.prefix(32).compactMap { path in
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let external = path.hasPrefix("/Volumes/") && url.pathComponents.count >= 4
            let relative = String(path.dropFirst(home.path.count + 1))
            guard !CodexLibrary.contains(path),
                  !url.pathComponents.contains(where: { Self.sensitive($0) }),
                  !path.split(separator: "/").contains(".."), !path.contains("/./"),
                  (includeExternal && external) || (path.hasPrefix(home.path + "/") &&
                     (relative == ".codex/worktrees" || (!relative.contains("/") && !relative.hasPrefix(".")
                        && !["Library", "Applications", "Pictures", "Music", "Movies"].contains(relative)))),
                  isPlain(path, directory: true) else { return nil }
            let volume = Volume(url)
            guard volume.local, volume.id != nil, includeExternal || !volume.external,
                  !externalOnly || volume.external else { return nil }
            return url
        }
    }

    func projectFileValid(_ kind: Kind, parent: String, name: String) -> Bool {
        guard !CodexLibrary.contains(home.path), kind.matches(name),
              kind == .flutter || isPlain(home.path + "/.git", directory: true) else { return false }
        switch kind {
        case .python:
            let source = String(name.prefix { $0 != "." }) + ".py"
            return parent == kind.directory && isPlain(home.path + "/src/" + source, directory: false)
        case .ruff:
            return parent.range(of: #"^\.ruff_cache/[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil
        case .flutter, .dex:
            return projectFolders(kind).contains(parent) && isPlain(home.path + "/pubspec.yaml", directory: false)
        default: return false
        }
    }

    // Positive format checks only for narrow, regenerable cache types.
    // Read a bounded prefix from the same inode. Never execute or deserialize it.
    func verifiedCache(_ kind: Kind, parent: String, name: String, fd: Int32, info: stat) -> Bool {
        guard [.flutter, .python, .ruff, .go].contains(kind) else { return false }
        let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { return false }
        defer { close(file) }
        var current = stat()
        guard fstat(file, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              current.st_size == info.st_size, current.st_mode & S_IFMT == S_IFREG else { return false }
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = buffer.withUnsafeMutableBytes { pread(file, $0.baseAddress, $0.count, 0) }
        guard count > 16 else { return false }
        let bytes = buffer.prefix(count)
        switch kind {
        case .flutter:
            return parent == kind.directory && bytes.starts(with: [0x90, 0xab, 0xcd, 0xef])
                && isPlain(home.path + "/test", directory: true)
        case .python:
            let source = home.path + "/src/" + name.prefix { $0 != "." } + ".py"
            var py = stat()
            guard parent == kind.directory, isPlain(String(source), directory: false),
                  lstat(String(source), &py) == 0, py.st_mode & S_IFMT == S_IFREG,
                  py.st_dev == info.st_dev, bytes[2...7].elementsEqual([13, 10, 0, 0, 0, 0]),
                  bytes[16] & 0x7f == 0x63 else { return false }
            // Timestamp-based CPython cache: source modification time and size.
            func word(_ start: Int) -> UInt32 {
                bytes[start..<(start + 4)].reversed().reduce(0) { ($0 << 8) | UInt32($1) }
            }
            return word(8) == UInt32(truncatingIfNeeded: py.st_mtimespec.tv_sec)
                && word(12) == UInt32(exactly: py.st_size)
        case .ruff:
            guard bytes.starts(with: home.path.utf8), bytes.dropFirst(home.path.utf8.count).first == 47 else { return false }
            let tag = open(home.path + "/.ruff_cache/CACHEDIR.TAG", O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard tag >= 0 else { return false }
            defer { close(tag) }
            var marker = stat()
            let signature = Array("Signature: 8a477f597d28d172789f06886806bc55".utf8)
            var prefix = [UInt8](repeating: 0, count: signature.count)
            return fstat(tag, &marker) == 0 && marker.st_mode & S_IFMT == S_IFREG &&
                marker.st_uid == getuid() && marker.st_dev == info.st_dev && marker.st_nlink == 1 &&
                pread(tag, &prefix, signature.count, 0) == signature.count && prefix == signature
        case .go:
            return parent == kind.directory + "/" + String(name.prefix(2)) && name.hasSuffix("-a")
                && bytes.starts(with: ("v1 " + name.dropLast(2) + " ").utf8)
        default: return false
        }
    }

    private func projectFolders(_ kind: Kind) -> [String] {
        switch kind {
        case .dex:
            return ["debug/mergeExtDexDebug", "profile/mergeExtDexProfile", "release/minifyReleaseWithR8"]
                .map { kind.directory + "/" + $0 }
        case .ruff:
            var limited = false
            return names(in: home.path + "/" + kind.directory, limit: 128, limited: &limited, directoriesOnly: true)
                .filter { $0.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+\z"#, options: .regularExpression) != nil }
                .prefix(8).map { kind.directory + "/" + $0 }
        default: return [kind.directory]
        }
    }

    // Only probe known module layouts, never recurse through an entire repository.
    private func flutterModules(limited: inout Bool) -> [URL] {
        var modules = ["flutter", "app"].map { home.appendingPathComponent($0, isDirectory: true) }
        for path in ["apps", "cross-platform/flutter/apps"] {
            let children = directories(home.appendingPathComponent(path), limited: &limited)
            if children.count > 32 { limited = true }
            modules += children.prefix(32)
        }
        return modules.filter {
            isPlain($0.path + "/pubspec.yaml", directory: false) &&
            isPlain($0.path + "/" + Kind.flutter.directory, directory: true)
        }
    }

    private func projectRepository(roots: [URL]) -> (DiskCleanup, String)? {
        guard !CodexLibrary.contains(home.path) else { return nil }
        var marker = stat()
        if lstat(home.path + "/.git", &marker) == 0 {
            guard isPlain(home.path + "/.git", directory: true) else { return nil }
        } else if errno != ENOENT { return nil }
        guard let top = try? git(["rev-parse", "--show-toplevel"]),
              top.hasSuffix("\n"), !top.dropLast().contains("\n") else { return nil }
        let repo = URL(fileURLWithPath: String(top.dropLast()), isDirectory: true)
        guard roots.contains(where: { repo.path == $0.path || (repo.path.hasPrefix($0.path + "/")
                  && repo.pathComponents.count <= $0.pathComponents.count + 2) }),
              isPlain(repo.path + "/.git", directory: true) else { return nil }
        if repo.path == home.path { return (self, "") }
        var limited = false
        let owner = DiskCleanup(home: repo, probeDeadline: probeDeadline)
        guard home.path.hasPrefix(repo.path + "/"), owner.flutterModules(limited: &limited).contains(where: { $0.path == home.path }),
              isPlain(home.path + "/lib", directory: true) else { return nil }
        let prefix = String(home.path.dropFirst(repo.path.count + 1)) + "/"
        let manifest = prefix + "pubspec.yaml"
        guard (try? owner.git(["ls-files", "--cached", "-z", "--", manifest])) == manifest + "\0",
              (try? owner.git(["ls-tree", "-z", "--name-only", "HEAD", "--", manifest])) == manifest + "\0"
        else { return nil }
        return (owner, prefix)
    }

    // Ignore unrelated edits only for verified standalone caches. The path
    // must be absent from HEAD and the index, and positively ignored by Git.
    func approvedProjects(_ batch: ArraySlice<Item>, rules: [String], deadline: ContinuousClock.Instant? = nil) -> Set<String> {
        let projects = Dictionary(grouping: batch.filter(\.kind.project), by: \.base)
        guard !projects.isEmpty, let roots = try? roots(includeExternal: batch.contains { $0.volume.external }) else { return [] }
        var allowed = Set<String>()
        for (base, items) in projects {
            if Task.isCancelled || deadline.map({ .now >= $0 }) == true { break }
            let engine = DiskCleanup(home: base, probeDeadline: deadline)
            guard let (repo, prefix) = engine.projectRepository(roots: roots) else { continue }
            let allowDEX = prefix.isEmpty && items.contains { $0.kind == .dex } &&
                (try? engine.git(["diff-index", "--quiet", "--no-ext-diff", "--ignore-submodules=all", "HEAD", "--"])) != nil
            let eligible = items.filter { item in
                (prefix.isEmpty || item.kind == .flutter) && (item.kind.standalone || allowDEX)
                    && engine.matchingRules(item.relativePath, by: rules) == item.matchedRules
                    && engine.projectFileValid(item.kind, parent: item.parent, name: item.name)
            }
            // Batch exact paths. Keep the pipe output bounded and preserve NUL separators.
            for start in stride(from: 0, to: eligible.count, by: 24) where !Task.isCancelled {
                let group = eligible[start..<min(start + 24, eligible.count)]
                let paths = group.map { prefix + $0.relativePath }
                guard let tracked = try? repo.git(["ls-tree", "--name-only", "-z", "HEAD", "--"] + paths),
                      let ignored = try? repo.git(["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--"] + paths)
                else { continue }
                let verified = Set(ignored.split(separator: "\0")).subtracting(tracked.split(separator: "\0"))
                for (item, path) in zip(group, paths) where verified.contains(path[...]) { allowed.insert(item.path) }
            }
        }
        return allowed
    }

    /// Quick scans only check independent project caches. Directory measurement
    /// and DEX review require a deep scan. Estimates never authorize a file.
    func inspectStorage(_ mole: MolePreview?, now: Date, rules: [String], items: inout [Item],
                        notes: inout [Note], limited: inout Bool, includeExternal: Bool, scanGradle: Bool,
                        deadline: ContinuousClock.Instant) throws {
        let externalOnly = includeExternal && mole == nil
        var seen = Set<String>()
        func measure(_ url: URL, _ title: String, _ reason: String, version: String? = nil) throws {
            try Task.checkCancellation()
            guard notes.count < 240, .now < deadline else { limited = true; return }
            guard isPlain(url.path, directory: true), seen.insert(url.path).inserted else { return }
            let args = version == nil ? ["-skPx", url.path] : ["-kPx", "-d", "1", url.path]
            let result = try? output("/usr/bin/du", args)
            try Task.checkCancellation()
            var kb: Int64?
            for line in result?.split(separator: "\n") ?? [] {
                let fields = line.split(separator: "\t", maxSplits: 1)
                guard fields.count == 2, let size = Int64(fields[0]), size >= 0, size <= Int64.max / 1024 else { continue }
                if fields[1] == url.path { kb = size; continue }
                guard let version else { continue }
                for (child, label, impact) in [
                    ("transforms", "依赖转换", "多个文件共用索引，单删会破坏转换结果，保留。"),
                    ("generated-gradle-jars", "生成的 JAR", "版本共享，移除后需重新生成，保留。")
                ] where fields[1] == url.path + "/" + child {
                    notes.append(Note(version + " · " + label, url.appendingPathComponent(child),
                                      DiskFormatter.format(bytes: size * 1024) + "B", impact))
                }
            }
            if kb == nil { limited = true }
            notes.append(Note(title, url, kb.map { $0 == 0 ? "0 B" : DiskFormatter.format(bytes: $0 * 1024) + "B" } ?? "未测得", reason))
        }

        if includeExternal, .now < deadline, let homeID = Volume(home).id {
            var volumes = Set<String>()
            for library in CodexLibrary.allCases {
                try Task.checkCancellation()
                do {
                    guard let note = try mountedMediaNote(library, homeID: homeID),
                          let id = note.volume.id, volumes.insert(id).inserted else { continue }
                    notes.append(note)
                } catch { limited = true }
            }
        }
        let gradleRoot = home.appendingPathComponent(".gradle/caches")
        let gradle = scanGradle ? gradleRoot.resolvingSymlinksInPath() : gradleRoot
        let hasGradle = scanGradle && !CodexLibrary.contains(gradle.path) &&
            gradle.path.hasSuffix("/.gradle/caches") && Volume(gradle).local && isPlain(gradle.path, directory: true)
        for hint in mole?.hints ?? [] {
            let parts = hint.components(separatedBy: "   ")
            guard parts.count == 2 else { continue }
            let path: String
            let reason: String
            switch parts[0] {
            case "Gradle 缓存":
                guard scanGradle else { continue }
                path = ".gradle/caches"
                reason = "含依赖与转换结果。子项已计入总量，不能整删。"
            case "模拟器数据": path = "Library/Developer/CoreSimulator/Devices"; reason = "可能含应用数据和登录状态，保留。"
            case "Flutter SDK": path = "fvm/versions"; reason = "工程可能绑定特定版本，保留。"
            case "AI 工作树": path = ".codex/worktrees"; reason = "可能含未提交源码，保留。"
            default: continue // Build artifacts is a mixed-volume sample only.
            }
            notes.append(Note(parts[0], home.appendingPathComponent(path).resolvingSymlinksInPath(), parts[1], reason))
        }
        if hasGradle {
            let excluded = protected(".gradle/caches/build-cache-1", by: rules)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: gradle.path))?.sorted().prefix(40) ?? [] {
                guard name.range(of: #"^[0-9a-z.-]+\z"#, options: .regularExpression) != nil else { continue }
                let url = gradle.appendingPathComponent(name)
                let reason = name == "build-cache-1" ? "仅可选已核验的资源压缩缓存，保留符号、锁和未知任务。"
                    : name.hasPrefix("modules") ? "含下载依赖，移除可能导致离线构建失败。" : "含共享索引或编译缓存，可能仍在使用。"
                let version = name.range(of: #"^[0-9]+(\.[0-9]+){1,2}\z"#, options: .regularExpression) != nil
                try measure(url, "Gradle · " + name, (excluded ? "Mole 保护名单 · " : "") + reason,
                            version: version ? name : nil)
            }
        }

        let targets = [("build", "构建目录", "含应用包、签名或符号，不能整删。"),
                       (".dart_tool", "Dart 工具目录", "含源码、dSYM 和构建标记，保留。"),
                       ("dist", "打包产物", "可能是唯一交付副本，保留。"),
                       ("node_modules", "Node 依赖", "移除会影响运行或离线开发。"),
                       ("Pods", "CocoaPods 依赖", "可能有本地修改或受版本管理，保留。"),
                       (".venv", "Python 环境", "移除会破坏当前环境。"),
                       ("obj", "项目对象目录", "可能包含受版本管理的文件，保留。"),
                       ("build/app/intermediates", "Android 中间产物", "影响增量编译，仅复核特定 DEX 文件。"),
                       ("build/macos/Build/Intermediates.noindex", "macOS 中间产物", "影响增量编译，保留符号与关联文件。"),
                       ("build/app/outputs", "Android 安装包", "可能涉及签名、交付或路径依赖，保留。"),
                       ("build/ios/iphonesimulator", "模拟器 App", "可能依赖原路径，保留签名与应用。")]
        var projects = Set<String>(), candidates = [Item]()
        let starts = try roots(includeExternal: includeExternal, externalOnly: externalOnly)
        var queue = starts.map { ($0, 0, DiskCleanup(home: $0)) }
        var pos = 0
        while pos < queue.count {
            try Task.checkCancellation()
            guard pos < 1800, .now < deadline, notes.count < 240 else { limited = true; break }
            let (base, depth, root) = queue[pos]
            pos += 1
            guard projects.insert(base.path).inserted else { continue }
            if depth < 2 {
                let children = root.directories(base, limited: &limited)
                if children.count > 1800 - queue.count { limited = true }
                queue += children.prefix(1800 - queue.count).map { ($0, depth + 1, root) }
            }
            let engine = DiskCleanup(home: base)
            let names = Set(root.names(in: base.path, limit: 2048, limited: &limited))
            guard !names.isDisjoint(with: [".git", "pubspec.yaml", "package.json", "pyproject.toml", "requirements.txt", "src", ".ruff_cache"]) else { continue }
            let moduleOnly = depth > 2
            if !moduleOnly && names.contains(".git") && isPlain(base.path + "/.git", directory: true) {
                for module in engine.flutterModules(limited: &limited) {
                    guard queue.count < 1800 else { limited = true; break }
                    queue.append((module, 3, root))
                }
            }
            for (path, title, reason) in targets where mole != nil && !moduleOnly && names.contains(String(path.prefix { $0 != "/" })) {
                try measure(base.appendingPathComponent(path), title, reason)
            }
            if mole != nil && !moduleOnly && names.contains("build") {
                for mode in ["release", "profile"] {
                    for folder in ["apk/" + mode, "flutter-apk"] {
                        let url = base.appendingPathComponent("build/app/outputs/" + folder + "/app-" + mode + ".apk")
                        var info = stat()
                        guard isPlain(url.path, directory: false), lstat(url.path, &info) == 0, info.st_blocks > 0 else { continue }
                        notes.append(Note("APK · " + mode, url, DiskFormatter.format(bytes: info.st_blocks * 512) + "B",
                                          "保留签名与交付路径。相同大小不能证明已有等价副本。"))
                    }
                }
            }
            let volume = Volume(base)
            guard volume.local, volume.id != nil, includeExternal || !volume.external,
                  !externalOnly || volume.external else { continue }
            for kind in Kind.allCases where kind.project && (mole != nil || kind.standalone) && (!moduleOnly || kind == .flutter) && names.contains(String(kind.directory.prefix { $0 != "/" })) {
                guard engine.isPlain(base.path + "/" + kind.directory, directory: true) else { continue }
                for parent in engine.projectFolders(kind) {
                    let files = engine.names(in: base.path + "/" + parent, limit: 1024, limited: &limited)
                    if files.isEmpty { continue }
                    try? engine.withDirectory(parent) { fd, directory in
                        for name in files where kind.matches(name) {
                            guard notes.count < 240, candidates.count < min(128, 512 - items.count),
                                  !Task.isCancelled, .now < deadline else { limited = true; break }
                            guard let item = engine.candidate(kind, parent: parent, name: name, fd: fd, directory: directory,
                                                              cutoff: Int.max, rules: [], volume: volume) else { continue }
                            let cutoff = Int(now.timeIntervalSince1970) - (kind.standalone ? Self.cacheQuietPeriod : Self.minimumAge)
                            if let verified = engine.candidate(kind, parent: parent, name: name, fd: fd, directory: directory,
                                                               cutoff: cutoff, rules: rules, volume: volume, manual: true) {
                                candidates.append(verified)
                            } else if item.changed >= cutoff {
                                notes.append(Note(item, (kind.standalone ? "近 24 小时有变动 · " : "近 30 天有活动 · ") + kind.effect))
                            } else {
                                let prefix = engine.protected(item.relativePath, by: rules) ? "Mole 保护名单 · " : ""
                                notes.append(Note(item, prefix + "近期有活动或无法验证为可重建缓存。"))
                            }
                        }
                    }
                }
            }
        }
        let approved = approvedProjects(candidates[...], rules: rules, deadline: deadline)
        if .now >= deadline { limited = true }
        try Task.checkCancellation()
        for item in candidates {
            if approved.contains(item.path) { items.append(item) }
            else { notes.append(Note(item, "源码、Git 忽略规则或工作区状态未通过核验。")) }
        }
        guard let mole else { return }
        let included = Set(items.map(\.path))
        for entry in mole.entries.prefix(80) {
            let url = home.appendingPathComponent(entry.relative)
            if included.contains(url.path) { continue }
            notes.append(Note("Mole 参考路径", url.resolvingSymlinksInPath(),
                              entry.estimate.map { $0 == 0 ? "0 B" : DiskFormatter.format(bytes: $0) + "B" } ?? "未测得",
                              "未通过单文件检查，不整项清理。"))
        }
        if mole.entries.count > 80 { limited = true }
        // Show storage hints separately from selectable files.
        notes.sort { lhs, rhs in
            func priority(_ note: Note) -> Int {
                if note.title == Kind.flutter.rawValue || note.title == "Gradle 缓存" { return 0 }
                if note.title == "Gradle · build-cache-1" { return 1 }
                if note.group.hasPrefix("可重建") { return 2 }
                if note.group.hasPrefix("需复核") { return 3 }
                if note.title.hasPrefix("APK") { return 4 }
                return 5
            }
            return priority(lhs) < priority(rhs)
        }
    }
}
