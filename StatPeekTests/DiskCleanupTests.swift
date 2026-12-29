import zlib
import Foundation
import XCTest

// Foundation may return /var (a symlink) even from resolvingSymlinksInPath().
func isolatedCleanupHome() throws -> URL {
    let path = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path)).appendingPathComponent(UUID().uuidString)
}

final class DiskCleanupTests: XCTestCase {
    let fm = FileManager.default
    let future = Date().addingTimeInterval(31 * 86400)

    private func fixture(_ test: (DiskCleanup, URL) throws -> Void) throws {
        let home = try isolatedCleanupHome()
        let root = home.appendingPathComponent(DiskCleanup.Kind.npm.directory)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        try test(DiskCleanup(home: home), root)
    }

    private func log(_ root: URL, _ number: Int) throws -> URL {
        let file = root.appendingPathComponent("2026-01-01T01_02_03_456Z-debug-\(number).log")
        try Data(repeating: 1, count: 16384).write(to: file)
        return file
    }

    private func confirmAll(_ plan: DiskCleanup.Plan) throws -> DiskCleanup.Plan {
        try XCTUnwrap(plan.confirmedSelection(IndexSet(plan.items.indices)))
    }

    func testOnlyIdleGeneratedFilesNotBusyOrLinked() throws {
        try fixture { engine, root in
            let eligible = try log(root, 1)
            let busy = try FileHandle(forReadingFrom: log(root, 2))
            defer { try? busy.close() }
            let linked = try log(root, 3)
            try fm.linkItem(at: linked, to: root.appendingPathComponent("kept"))
            try fm.createSymbolicLink(at: root.appendingPathComponent("2026-01-01T01_02_03_456Z-debug-4.log"),
                                      withDestinationURL: eligible)
            try Data([1]).write(to: root.appendingPathComponent("notes.log"))
            XCTAssertTrue(try engine.scan().items.isEmpty)
            let plan = try engine.scan(now: future)
            XCTAssertEqual(plan.items.map(\.name), [eligible.lastPathComponent])
            XCTAssertEqual(plan.amount, "16.4KB")
            var approved = [String]()
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .failed)
            XCTAssertEqual(engine.apply(try confirmAll(plan), now: future) { _, name, _ in approved.append(name); return 0 }, .completed)
            XCTAssertEqual(approved, [eligible.lastPathComponent])
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).count, 6)
            XCTAssertTrue(fm.fileExists(atPath: eligible.path))
        }
    }

    func testReviewIsAnUpperBoundEvenIfFilesChange() throws {
        try fixture { engine, root in
            let changed = try log(root, 1), replaced = try log(root, 2), busy = try log(root, 3)
            let plan = try confirmAll(engine.scan(now: future))
            XCTAssertEqual(plan.items.count, 3)
            try Data([2, 3]).write(to: changed)
            try fm.removeItem(at: replaced)
            try fm.createSymbolicLink(at: replaced, withDestinationURL: changed)
            let handle = try FileHandle(forReadingFrom: busy)
            defer { try? handle.close() }
            let fresh = try log(root, 4)
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .skipped(3))
            XCTAssertEqual(try Data(contentsOf: replaced), Data([2, 3]))
            XCTAssertTrue(fm.fileExists(atPath: fresh.path))
        }
    }

    func testChangedProtectionRedirectAndBadConfigFailClosed() throws {
        try fixture { engine, root in
            let file = try log(root, 1)
            let plan = try confirmAll(engine.scan(now: future))
            let rules = engine.home.appendingPathComponent(".config/mole/whitelist")
            try fm.createDirectory(at: rules.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("~/.npm/_logs/*debug-1.log\n".utf8).write(to: rules)
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .skipped(1))
            try Data((engine.home.path + "/.npm\n").utf8).write(to: rules)
            XCTAssertTrue(try engine.scan(now: future).protected.contains(.npm))
            try Data([0xff]).write(to: rules)
            XCTAssertThrowsError(try engine.scan(now: future))
            XCTAssertThrowsError(try engine.quickScan(now: future))
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .failed)
            try fm.removeItem(at: rules)
            let moved = engine.home.appendingPathComponent("moved")
            try fm.moveItem(at: root, to: moved)
            try fm.createSymbolicLink(at: root, withDestinationURL: moved)
            XCTAssertTrue(try engine.scan(now: future).unavailable.contains(.npm))
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .skipped(1))
            XCTAssertTrue(fm.fileExists(atPath: file.path))
        }
    }

    func testExpiredReviewNeverDeletes() throws {
        try fixture { engine, root in
            let file = try log(root, 1)
            let plan = try engine.scan(now: future)
            XCTAssertEqual(plan.items.count, 1)
            let stale = DiskCleanup.Plan(items: plan.items, unavailable: [], protected: [],
                                         checked: .now.advanced(by: .seconds(-301)))
            XCTAssertNil(stale.confirmedSelection([0]))
            XCTAssertEqual(engine.apply(stale, now: future, remove: unexpectedRemoval), .failed)
            XCTAssertTrue(fm.fileExists(atPath: file.path))
        }
    }

    private func unexpectedRemoval(_ fd: Int32, _ name: String, _ flags: Int32) -> Int32 {
        XCTFail("Unexpected file operation on \(name)")
        return -1
    }

    func testExternalScanNeverFallsBackToHomeOrAcceptsItsCaches() throws {
        try fixture { engine, root in
            let file = try log(root, 1)
            for library in DiskCleanup.CodexLibrary.allCases {
                let media = engine.home.appendingPathComponent(library.rawValue)
                try fm.createDirectory(at: media, withIntermediateDirectories: true)
                try Data(repeating: 3, count: 16_384).write(to: media.appendingPathComponent("draft.png"))
            }
            let prior = try engine.scan(now: future)
            XCTAssertEqual(prior.items.map(\.path), [file.path])
            let scan = try engine.externalScan(now: future)
            XCTAssertEqual(scan.source, .external)
            XCTAssertTrue(scan.includesExternal)
            XCTAssertNil(scan.mole)
            XCTAssertTrue(scan.items.isEmpty)
            XCTAssertFalse(scan.notes.contains(where: \.isMediaLibrary))
            XCTAssertTrue(try engine.externalScan(now: future, budget: .zero).limited)
            let mixed = DiskCleanup.Plan(items: prior.items, unavailable: [], protected: [], includesExternal: true)
            XCTAssertNil(mixed.confirmedSelection([0]))
            XCTAssertEqual(engine.apply(mixed, now: future, remove: unexpectedRemoval), .failed)
        }
    }

    func testCodexLibraryPathsMatchWholeComponentsAndRejectMoleEntries() throws {
        try fixture { engine, root in
            let ordinaryLog = try log(root, 1)
            var paths = [ordinaryLog.path]
            for path in [".codex/visualizations", "Documents/Codex", ".codex/generated_images"] {
                let library = engine.home.path + "/" + path
                XCTAssertTrue(DiskCleanup.CodexLibrary.contains(library))
                XCTAssertTrue(DiskCleanup.CodexLibrary.contains(library.uppercased() + "/build/test_cache"))
                XCTAssertFalse(DiskCleanup.CodexLibrary.contains(library + "Demo/build"))
                paths += [library, library + "/.npm/_logs/" + ordinaryLog.lastPathComponent]
            }
            XCTAssertTrue(DiskCleanup.CodexLibrary.contains("/Volumes/Test/Documents/./Codex/.gradle"))
            let filtered = try mockMole(engine.home, paths)
            XCTAssertEqual(filtered.entries.map(\.relative), [DiskCleanup.Kind.npm.directory + "/" + ordinaryLog.lastPathComponent])
        }
    }

    func testDocumentsProjectDiscoverySkipsCodexButNotSimilarlyNamedProjects() throws {
        try fixture { engine, _ in
            let config = engine.home.appendingPathComponent(".config/mole")
            try fm.createDirectory(at: config, withIntermediateDirectories: true)
            try Data("~/Documents\n~/Documents/Codex\n".utf8).write(to: config.appendingPathComponent("purge_paths"))
            for folder in ["Codex", "CodexDemo"] {
                let project = engine.home.appendingPathComponent("Documents/" + folder + "/Test")
                let output = project.appendingPathComponent(DiskCleanup.Kind.flutter.directory)
                try fm.createDirectory(at: output, withIntermediateDirectories: true)
                try Data("name: demo".utf8).write(to: project.appendingPathComponent("pubspec.yaml"))
                let file = String(repeating: "a", count: 32) + ".cache.dill.track.dill"
                try Data(repeating: 1, count: 8192).write(to: output.appendingPathComponent(file))
            }
            let mole = try mockMole(engine.home, [])
            for plan in [try engine.quickScan(now: future), try engine.scan(now: future, mole: mole),
                         try engine.scan(now: future, mole: mole, includeExternal: true)] {
                XCTAssertTrue(plan.items.isEmpty)
                XCTAssertFalse(plan.notes.contains { $0.path.contains("/Documents/Codex/") })
                XCTAssertTrue(plan.notes.contains { $0.path.contains("/Documents/CodexDemo/Test/build/") })
            }
        }
    }

    func testExternalScanRejectsRedirectedProtectionList() throws {
        try fixture { engine, root in
            let file = try log(root, 1)
            let rules = engine.home.appendingPathComponent(".config/mole/whitelist")
            try fm.createDirectory(at: rules.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: rules, withDestinationURL: file)
            XCTAssertThrowsError(try engine.externalScan(now: future))
        }
    }

    func testQuickScanWithoutMoleRequiresConfirmationEvenForOrdinaryFiles() throws {
        try fixture { engine, root in
            let npm = try log(root, 1)
            let key = String(repeating: "ab", count: 32)
            let extra: [(DiskCleanup.Kind, String)] = [
                (.bottles, key + "--demo-1.0.arm64.bottle.tar.gz"),
                (.simulator, "CoreSimulator.prev.log"),
                (.go, "ab/" + key + "-a"),
                (.metadata, "demo.json")
            ]
            for (kind, name) in extra {
                let file = engine.home.appendingPathComponent(kind.directory + "/" + name)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 1, count: 8192).write(to: file)
            }
            XCTAssertEqual(try engine.scan(now: future).source, .panel)
            let plan = try engine.quickScan(now: future)
            XCTAssertEqual(plan.source, .quick)
            XCTAssertNil(plan.mole)
            XCTAssertFalse(plan.includesExternal)
            XCTAssertEqual(Set(plan.items.map(\.kind)), [.npm, .bottles, .simulator, .go])
            XCTAssertTrue(plan.items.allSatisfy { !$0.needsException && !$0.volume.external })
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .failed)
            let index = try XCTUnwrap(plan.items.firstIndex { $0.path == npm.path })
            let selected = try XCTUnwrap(plan.selecting([index]))
            XCTAssertEqual(selected.source, .quick)
            XCTAssertEqual(engine.apply(selected, now: future, remove: unexpectedRemoval), .failed)
            let confirmed = try XCTUnwrap(plan.confirmedSelection([index]))
            XCTAssertEqual(confirmed.source, .quick)
            var recorded = [String]()
            XCTAssertEqual(engine.apply(confirmed, now: future) { _, name, _ in recorded.append(name); return 0 }, .completed)
            XCTAssertEqual(recorded, [npm.lastPathComponent])
            XCTAssertTrue(fm.fileExists(atPath: npm.path))
        }
    }

    func testNewProtectionBetweenFilesStopsConfirmedQuickSelection() throws {
        try fixture { engine, root in
            let config = engine.home.appendingPathComponent(".config/mole")
            try fm.createDirectory(at: config, withIntermediateDirectories: true)
            let rules = config.appendingPathComponent("whitelist")
            let files = try [log(root, 1), log(root, 2)]
            let plan = try engine.quickScan(now: future)
            let approved = try XCTUnwrap(plan.confirmedSelection([0, 1]))
            var recorded = [String]()
            let outcome = engine.apply(approved, now: future) { _, name, _ in
                recorded.append(name)
                do { try Data("~/.npm/_logs\n".utf8).write(to: rules) }
                catch { XCTFail("Cannot create test rule") }
                return 0
            }
            XCTAssertEqual(recorded.count, 1)
            XCTAssertEqual(outcome, .skipped(1))
            XCTAssertTrue(files.allSatisfy { fm.fileExists(atPath: $0.path) })
        }
    }

    func testQuickScanExhaustedBudgetReturnsPartialPreview() throws {
        try fixture { engine, root in
            let file = try log(root, 1)
            let plan = try engine.quickScan(now: future, budget: .zero)
            XCTAssertEqual(plan.source, .quick)
            XCTAssertTrue(plan.partial)
            XCTAssertTrue(plan.items.isEmpty)
            XCTAssertNil(plan.confirmedSelection([0]))
            XCTAssertTrue(fm.fileExists(atPath: file.path))
        }
    }

    func testMoleBoundedMergeAndConfirmation() throws {
        try fixture { engine, root in
            let local = try log(root, 3)
            let folder = engine.home.appendingPathComponent(DiskCleanup.Kind.metadata.directory)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let allowed = folder.appendingPathComponent(String(repeating: "a", count: 32) + ".json")
            let omitted = folder.appendingPathComponent(String(repeating: "b", count: 32) + ".json")
            let other = folder.appendingPathComponent("cache.db")
            let link = folder.appendingPathComponent(String(repeating: "c", count: 32) + ".json")
            for file in [allowed, omitted, other] { try Data(repeating: 42, count: 8192).write(to: file) }
            try fm.createSymbolicLink(at: link, withDestinationURL: omitted)
            let paths = [allowed.path, allowed.path, local.path, other.path, link.path, "/tmp/file",
                         engine.home.path + "/../\(omitted.lastPathComponent)", engine.home.path + "/Documents/report"]
            let mole = try mockMole(engine.home, paths)
            XCTAssertEqual(mole.entries.count, 5)
            XCTAssertEqual(try engine.scan(now: future).items.count, 1)
            XCTAssertTrue(try engine.scan(mole: mole).items.isEmpty)
            let plan = try engine.scan(now: future, mole: mole)
            XCTAssertEqual(plan.source, .mole)
            XCTAssertEqual(plan.items.map(\.name), [local.lastPathComponent, allowed.lastPathComponent])
            XCTAssertEqual(plan.bytes, 24576)
            XCTAssertEqual(plan.mole?.hints, ["Gradle 缓存   22.97GB"])
            let rules = engine.home.appendingPathComponent(".config/mole/whitelist")
            try fm.createDirectory(at: rules.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("~/Library/Caches/pnpm/*\n".utf8).write(to: rules)
            var actions = [String]()
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .failed)
            let result = engine.apply(try confirmAll(plan), now: future) { _, name, _ in actions.append(name); return 0 }
            XCTAssertEqual(result, .skipped(1))
            XCTAssertEqual(actions, [local.lastPathComponent])
            XCTAssertTrue(try engine.scan(now: future, mole: mole).protected.contains(.metadata))
            for file in [allowed, omitted, other, local] { XCTAssertTrue(fm.fileExists(atPath: file.path)) }
        }
    }

    func testMoleDirectoryHintIsNotRecursive() throws {
        try fixture { engine, _ in
            let root = engine.home.appendingPathComponent(DiskCleanup.Kind.tnpm.directory)
            let child = root.appendingPathComponent("subfolder")
            try fm.createDirectory(at: child, withIntermediateDirectories: true)
            let eligible = try log(root, 1)
            _ = try log(child, 2)
            let mole = try mockMole(engine.home, [root.path, eligible.path])
            let plan = try engine.scan(now: future, mole: mole)
            XCTAssertEqual(plan.items.map(\.name), [eligible.lastPathComponent])
            try Data([0]).write(to: eligible)
            XCTAssertEqual(engine.apply(try confirmAll(plan), now: future, remove: unexpectedRemoval), .skipped(1))
        }
    }

    func testMalformedAndFailedMolePreviewsAreNotZero() throws {
        let home = try isolatedCleanupHome()
        XCTAssertThrowsError(try MolePreview(ledger: Data(), output: "Dry run cancelled", home: home))
        for text in ["truncated", "bad\0row\0", "id\0-1\01\0true\0dev\0path\0"] {
            XCTAssertThrowsError(try MolePreview(ledger: Data(text.utf8), output: "Dry run complete - no changes made", home: home))
        }
        let empty = try mockMole(home, [])
        XCTAssertTrue(empty.entries.isEmpty)
    }

    func testProbeRefusesOversizedOutputAndTimesOut() throws {
        func read(_ path: String, _ args: [String], timeout: TimeInterval) throws -> Data {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            defer { XCTAssertFalse(process.isRunning) }
            return try MolePreview.readProbe(process, pipe: pipe, deadline: nil, timeout: timeout)
        }
        XCTAssertEqual(try read("/usr/bin/head", ["-c", "80000", "/dev/zero"], timeout: 3).count, 80000)
        XCTAssertThrowsError(try read("/usr/bin/head", ["-c", "140000", "/dev/zero"], timeout: 3))
        XCTAssertThrowsError(try read("/bin/sleep", ["5"], timeout: 0.1))
    }

    func testMoleTimeoutAndCancellationStopProcessGroup() async throws {
        for cancel in [false, true] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", "/bin/sleep 30 & wait"]
            let task = Task.detached {
                try MolePreview.waitForPreview(process, timeout: cancel ? 30 : 0.1)
            }
            if cancel {
                for _ in 0..<100 where !process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
                task.cancel()
            }
            do { try await task.value; XCTFail("Should stop") }
            catch is CancellationError { XCTAssertTrue(cancel) }
            catch MolePreview.Failure.timeout { XCTAssertFalse(cancel) }
            XCTAssertFalse(process.isRunning)
            XCTAssertGreaterThan(process.processIdentifier, 1)
            for _ in 0..<50 where kill(-process.processIdentifier, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(kill(-process.processIdentifier, 0), -1)
        }
    }

    func testProjectTiersCheckCacheIndependentlyOfUnrelatedEdits() throws {
        try fixture { engine, _ in
            let base = engine.home.appendingPathComponent("Projects/Test")
            func write(_ path: String) throws {
                let file = base.appendingPathComponent(path)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 1, count: 8192).write(to: file)
            }
            let config = engine.home.appendingPathComponent(".config/mole")
            try fm.createDirectory(at: config, withIntermediateDirectories: true)
            try Data("~/Projects\n".utf8).write(to: config.appendingPathComponent("purge_paths"))
            try write("pubspec.yaml")
            try write("src/module.py")
            try write("src/keep.py")
            try write("src/__pycache__/keep.cpython-311.pyc")
            func git(_ args: [String]) throws {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                p.currentDirectoryURL = base
                p.arguments = ["-c", "user.email=fixture@example.invalid", "-c", "user.name=Fixture",
                               "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + args
                p.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
                try p.run()
                p.waitUntilExit()
                XCTAssertEqual(p.terminationStatus, 0)
            }
            try git(["init", "-q"])
            try git(["add", "-f", "."])
            try Data("build/\nsrc/__pycache__/\n.ruff_cache/\n".utf8).write(to: base.appendingPathComponent(".gitignore"))
            try git(["add", ".gitignore"])
            try git(["commit", "-qm", "fixture"])
            let flutter = String(repeating: "b", count: 32) + ".cache.dill.track.dill"
            let pyc = "module.cpython-311.pyc"
            for file in ["src/__pycache__/" + pyc, "src/__pycache__/missing.cpython-311.pyc",
                         "build/test_cache/build/" + flutter, "build/test_cache/build/original.dart",
                         "build/test_cache/build/key.p12", "build/test_cache/build/app.dSYM/Contents/" + flutter,
                         "build/app/intermediates/dex/debug/mergeExtDexDebug/classes.dex",
                         "build/app/outputs/apk/release/app-release.apk", ".ruff_cache/0.17.8/356"] {
                try write(file)
            }
            let kernel = base.appendingPathComponent("build/test_cache/build/" + flutter)
            try fm.createDirectory(at: base.appendingPathComponent("test"), withIntermediateDirectories: true)
            try (Data([0x90, 0xab, 0xcd, 0xef]) + Data(repeating: 2, count: 8192)).write(to: kernel)
            let tag = base.appendingPathComponent(".ruff_cache/CACHEDIR.TAG")
            let signature = "Signature: 8a477f597d28d172789f06886806bc55\n"
            try Data(signature.utf8).write(to: tag)
            try Data((base.path + "/src").utf8).write(to: base.appendingPathComponent(".ruff_cache/0.17.8/356"))
            var source = stat()
            XCTAssertEqual(lstat(base.path + "/src/module.py", &source), 0)
            var python = Data([167, 13, 13, 10, 0, 0, 0, 0])
            for word in [UInt32(source.st_mtimespec.tv_sec), UInt32(source.st_size)] {
                withUnsafeBytes(of: word.littleEndian) { python.append(contentsOf: $0) }
            }
            python.append(0xe3)
            try python.write(to: base.appendingPathComponent("src/__pycache__/" + pyc))
            let mole = try mockMole(engine.home, [])
            XCTAssertTrue(try engine.scan(now: future).items.isEmpty)
            XCTAssertTrue(try engine.scan(mole: mole).items.isEmpty)
            XCTAssertTrue(try engine.quickScan().items.isEmpty)
            let quick = try engine.quickScan(now: future)
            XCTAssertEqual(Set(quick.items.map(\.name)), [pyc, flutter, "356"])
            let ruff = try XCTUnwrap(quick.items.firstIndex { $0.kind == .ruff })
            let approvedRuff = try XCTUnwrap(quick.confirmedSelection([ruff]))
            try Data(("invalid\n" + signature).utf8).write(to: tag)
            XCTAssertEqual(engine.apply(approvedRuff, now: future, remove: unexpectedRemoval), .skipped(1))
            XCTAssertEqual(Set(try engine.quickScan(now: future).items.map(\.name)), [pyc, flutter])
            try Data(signature.utf8).write(to: tag)
            let plan = try engine.scan(now: future, mole: mole)
            XCTAssertEqual(Set(plan.items.map(\.name)), [pyc, flutter, "356", "classes.dex"])
            XCTAssertTrue(plan.notes.contains { $0.path.hasSuffix("/build/app/outputs") })
            XCTAssertNil(plan.selecting([]))
            XCTAssertNil(plan.selecting([plan.items.count]))
            let index = try XCTUnwrap(plan.items.firstIndex { $0.name == pyc })
            let subset = try XCTUnwrap(plan.confirmedSelection([index]))
            XCTAssertEqual(subset.checked, plan.checked)
            var names = [String]()
            XCTAssertEqual(engine.apply(subset, now: future) { _, name, _ in names.append(name); return 0 }, .completed)
            XCTAssertEqual(names, [pyc])
            try Data("~/Projects\n".utf8).write(to: config.appendingPathComponent("whitelist"))
            XCTAssertEqual(engine.apply(try confirmAll(plan), now: future, remove: unexpectedRemoval), .skipped(4))
            let prepared = try engine.scan(now: future, mole: mole)
            XCTAssertEqual(Set(prepared.items.map(\.name)), [flutter, pyc, "356"])
            XCTAssertTrue(prepared.items.allSatisfy(\.needsException))
            let chosen = try XCTUnwrap(prepared.confirmedSelection([try XCTUnwrap(prepared.items.firstIndex { $0.name == flutter })]))
            var wouldRemove = [String]()
            XCTAssertEqual(engine.apply(chosen, now: future) { _, name, _ in wouldRemove.append(name); return 0 }, .completed)
            XCTAssertEqual(wouldRemove, [flutter])
            try Data("changed".utf8).write(to: base.appendingPathComponent("src/module.py"))
            XCTAssertEqual(engine.apply(chosen, now: future) { _, name, _ in wouldRemove.append(name); return 0 }, .completed)
            XCTAssertEqual(wouldRemove, [flutter, flutter])
            try git(["add", "-f", "build/test_cache/build/" + flutter])
            XCTAssertEqual(engine.apply(chosen, now: future, remove: unexpectedRemoval), .skipped(1))
            try Data().write(to: config.appendingPathComponent("whitelist"))
            let changed = try engine.scan(now: future, mole: mole)
            XCTAssertEqual(changed.items.map(\.name), ["356"])
            XCTAssertEqual(engine.apply(subset, now: future, remove: unexpectedRemoval), .skipped(1))
            XCTAssertTrue(fm.fileExists(atPath: base.appendingPathComponent("src/__pycache__/" + pyc).path))
        }
    }

    private func archive(_ file: URL, task: String = "compressDemoDebugAssets", output: String = "image.png.jar",
                         key: String? = nil) throws {
        let stream = try XCTUnwrap(gzopen(file.path, "wb"))
        defer { gzclose(stream) }
        func write(_ data: Data) {
            XCTAssertEqual(data.withUnsafeBytes { gzwrite(stream, $0.baseAddress, UInt32(data.count)) }, Int32(data.count))
        }
        func record(_ name: String, _ data: Data) {
            var header = Data(count: 512)
            func field(_ start: Int, _ text: String) {
                header.replaceSubrange(start..<(start + text.utf8.count), with: text.utf8)
            }
            field(0, name)
            field(124, String(format: "%011o", data.count))
            field(148, "        ")
            field(156, "0")
            field(257, "ustar")
            field(148, String(format: "%06o\0 ", header.reduce(0) { $0 + Int($1) }))
            write(header)
            write(data)
            write(Data(count: (512 - data.count % 512) % 512))
        }
        let attributes = """
        buildCacheKey=\(key ?? file.lastPathComponent)
        gradleVersion=9.5.0
        identity=\\:app\\:\(task)
        type=org.gradle.api.internal.tasks.execution.TaskExecution
        """
        record("METADATA", Data(attributes.utf8))
        record("tree-outputDir/assets/" + output, Data(repeating: 3, count: 256))
        write(Data(count: 1024))
    }

    func testExceptionNeedsExplicitSubsetUnchangedRulesAndIdleFile() throws {
        try fixture { engine, _ in
            let config = engine.home.appendingPathComponent(".config/mole")
            let folder = engine.home.appendingPathComponent(DiskCleanup.Kind.gradle.directory)
            for dir in [config, folder] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
            let rules = config.appendingPathComponent("whitelist")
            let original = Data("~/.gradle/caches/*\n".utf8)
            try original.write(to: rules)
            let files = ["a","b","c"].map { folder.appendingPathComponent(String(repeating: $0, count: 32)) }
            let lock = folder.appendingPathComponent("build-cache-1.lock")
            try Data([1]).write(to: lock)
            for url in files.prefix(2) { try archive(url) }
            try archive(files[2], output: "cert.pem.jar")
            try archive(folder.appendingPathComponent(String(repeating: "d", count: 32)), task: "extractDebugNativeSymbolTables")
            try archive(folder.appendingPathComponent(String(repeating: "e", count: 32)), key: files[0].lastPathComponent)
            try Data([31, 139, 8] + [UInt8](repeating: 0, count: 128)).write(to: folder.appendingPathComponent(String(repeating: "f", count: 32)))
            let mole = try mockMole(engine.home, [])
            XCTAssertTrue(try engine.scan(now: future).items.isEmpty)
            XCTAssertTrue(try engine.quickScan(now: future).items.isEmpty)
            XCTAssertTrue(try engine.scan(mole: mole).items.isEmpty)
            let plan = try engine.scan(now: future, mole: mole)
            XCTAssertEqual(plan.items.count, 2)
            XCTAssertTrue(plan.items.allSatisfy(\.needsException))
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .failed)
            let index = try XCTUnwrap(plan.items.firstIndex { $0.path == files[0].path })
            let preview = try XCTUnwrap(plan.selecting([index]))
            XCTAssertEqual(engine.apply(preview, now: future, remove: unexpectedRemoval), .failed)
            let confirmed = try XCTUnwrap(plan.confirmedSelection([index]))
            var recorded = [String]()
            XCTAssertEqual(engine.apply(confirmed, now: future) { _, name, _ in recorded.append(name); return 0 }, .completed)
            XCTAssertEqual(recorded, [files[0].lastPathComponent])
            XCTAssertEqual(try Data(contentsOf: rules), original)
            let openFile = try FileHandle(forReadingFrom: files[0])
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            try openFile.close()
            try Data("~/.gradle/caches/*\n~/.gradle\n".utf8).write(to: rules)
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            try Data().write(to: rules)
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            try original.write(to: rules)
            let busy = try FileHandle(forReadingFrom: lock)
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            try busy.close()
            try Data([1]).write(to: lock, options: .atomic)
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            let rescanned = try engine.scan(now: future, mole: mole)
            let again = try XCTUnwrap(rescanned.confirmedSelection([try XCTUnwrap(rescanned.items.firstIndex { $0.name == files[0].lastPathComponent })]))
            try archive(files[0], output: "signing.jks.jar")
            XCTAssertEqual(engine.apply(again, now: future, remove: unexpectedRemoval), .skipped(1))
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            for file in files { XCTAssertTrue(fm.fileExists(atPath: file.path)) }
        }
    }

    func testNestedFlutterUsesTrackedManifestAndIgnoredCacheOnly() throws {
        try fixture { engine, _ in
            let repo = engine.home.appendingPathComponent("Projects/team/example")
            let config = engine.home.appendingPathComponent(".config/mole")
            let fileName = String(repeating: "a", count: 32) + ".cache.dill.track.dill"
            let path = "build/test_cache/build/" + fileName
            let kernel = Data([0x90, 0xab, 0xcd, 0xef]) + Data(repeating: 2, count: 8192)
            let modules = ["app", "flutter", "cross-platform/flutter/apps/android", "apps/untracked", "vendor"]
            for name in modules {
                let module = repo.appendingPathComponent(name)
                for dir in ["test", "lib", "build/test_cache/build"] {
                    try fm.createDirectory(at: module.appendingPathComponent(dir), withIntermediateDirectories: true)
                }
                try Data("name: demo".utf8).write(to: module.appendingPathComponent("pubspec.yaml"))
            }
            try fm.createDirectory(at: config, withIntermediateDirectories: true)
            try Data("~/Projects\n".utf8).write(to: config.appendingPathComponent("purge_paths"))
            try Data("~/Projects\n".utf8).write(to: config.appendingPathComponent("whitelist"))
            try Data("build/\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
            func git(_ args: [String]) throws {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                p.currentDirectoryURL = repo
                p.arguments = ["-c", "user.email=fixture@example.invalid", "-c", "user.name=Fixture",
                               "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + args
                p.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
                try p.run()
                p.waitUntilExit()
                XCTAssertEqual(p.terminationStatus, 0)
            }
            try git(["init", "-q"])
            try git(["add", ".gitignore", "app", "flutter", "cross-platform", "vendor"])
            try git(["commit", "-qm", "fixture"])
            for module in modules { try kernel.write(to: repo.appendingPathComponent(module + "/" + path)) }
            try Data("name: edited".utf8).write(to: repo.appendingPathComponent("app/pubspec.yaml"))
            let mole = try mockMole(engine.home, [])
            let roots = config.appendingPathComponent("purge_paths")
            try Data().write(to: roots)
            XCTAssertTrue(try engine.quickScan(now: future).items.isEmpty)
            try fm.removeItem(at: roots)
            let plan = try engine.quickScan(now: future)
            XCTAssertEqual(plan.source, .quick)
            XCTAssertNil(plan.mole)
            XCTAssertEqual(Set(try engine.scan(now: future, mole: mole).items.map(\.path)), Set(plan.items.map(\.path)))
            XCTAssertEqual(Set(plan.items.map(\.base.lastPathComponent)), ["app", "flutter", "android"])
            XCTAssertTrue(plan.items.allSatisfy { $0.needsException && !$0.volume.external })
            XCTAssertFalse(plan.includesExternal)
            XCTAssertEqual(plan.amount, plan.internalAmount)
            XCTAssertEqual(engine.apply(plan, now: future, remove: unexpectedRemoval), .failed)
            let index = try XCTUnwrap(plan.items.firstIndex { $0.base.lastPathComponent == "app" })
            let selected = try XCTUnwrap(plan.selecting([index]))
            XCTAssertEqual(engine.apply(selected, now: future, remove: unexpectedRemoval), .failed)
            let confirmed = try XCTUnwrap(plan.confirmedSelection([index]))
            XCTAssertTrue(confirmed.selectionConfirmed)
            let file = repo.appendingPathComponent("app/" + path)
            let busy = try FileHandle(forReadingFrom: file)
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            try busy.close()
            XCTAssertEqual(engine.apply(confirmed, now: future) { _, name, _ in
                XCTAssertEqual(name, fileName)
                return 0
            }, .completed)
            let rules = config.appendingPathComponent("whitelist")
            try Data().write(to: rules)
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            try Data("~/Projects\n".utf8).write(to: rules)
            try git(["add", "-f", "app/" + path])
            XCTAssertEqual(engine.apply(confirmed, now: future, remove: unexpectedRemoval), .skipped(1))
            try git(["rm", "--cached", "-q", "flutter/pubspec.yaml"])
            let updated = try engine.scan(now: future, mole: mole, includeExternal: true)
            XCTAssertTrue(updated.includesExternal)
            XCTAssertEqual(updated.items.map(\.base.lastPathComponent), ["android"])
            XCTAssertEqual(try Data(contentsOf: file), kernel)
        }
    }

    func testGeneratedNameRestrictions() {
        XCTAssertFalse(DiskCleanup.Kind.bottles.matches("notes.tar.gz"))
        XCTAssertTrue(DiskCleanup.Kind.bottles.matches(String(repeating: "a", count: 64) + "--tool-1.0.arm64.bottle.tar.gz"))
        XCTAssertFalse(DiskCleanup.Kind.simulator.matches("CoreSimulator.log"))
        XCTAssertTrue(DiskCleanup.Kind.simulator.matches("CoreSimulator.prev.log"))
        XCTAssertTrue(DiskCleanup.Kind.go.matches(String(repeating: "b", count: 64) + "-a"))
        XCTAssertFalse(DiskCleanup.Kind.go.matches("main.go"))
    }
}

func mockMole(_ home: URL, _ paths: [String]) throws -> MolePreview {
    let data = paths.enumerated().map { index, path in
        ["id\(index)", "999999", "1", "true", "Developer tools", path, ""].joined(separator: "\0")
    }.joined()
    return try MolePreview(ledger: Data(data.utf8),
        output: "  ⊙ Gradle caches · 22.97GB · ~/.gradle/caches\nDry run complete - no changes made", home: home)
}
