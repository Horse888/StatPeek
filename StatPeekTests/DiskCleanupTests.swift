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
            XCTAssertEqual(engine.apply(plan, now: future), .completed)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).count, 5)
            XCTAssertFalse(fm.fileExists(atPath: eligible.path))
        }
    }

    func testReviewIsAnUpperBoundEvenIfFilesChange() throws {
        try fixture { engine, root in
            let changed = try log(root, 1), replaced = try log(root, 2), busy = try log(root, 3)
            let plan = try engine.scan(now: future)
            XCTAssertEqual(plan.items.count, 3)
            try Data([2, 3]).write(to: changed)
            try fm.removeItem(at: replaced)
            try fm.createSymbolicLink(at: replaced, withDestinationURL: changed)
            let handle = try FileHandle(forReadingFrom: busy)
            defer { try? handle.close() }
            let fresh = try log(root, 4)
            XCTAssertEqual(engine.apply(plan, now: future), .skipped(3))
            XCTAssertEqual(try Data(contentsOf: replaced), Data([2, 3]))
            XCTAssertTrue(fm.fileExists(atPath: fresh.path))
        }
    }

    func testChangedProtectionRedirectAndBadConfigFailClosed() throws {
        try fixture { engine, root in
            let file = try log(root, 1)
            let plan = try engine.scan(now: future)
            let rules = engine.home.appendingPathComponent(".config/mole/whitelist")
            try fm.createDirectory(at: rules.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("~/.npm/_logs/*debug-1.log\n".utf8).write(to: rules)
            XCTAssertEqual(engine.apply(plan, now: future), .skipped(1))
            try Data((engine.home.path + "/.npm\n").utf8).write(to: rules)
            XCTAssertTrue(try engine.scan(now: future).protected.contains(.npm))
            try Data([0xff]).write(to: rules)
            XCTAssertThrowsError(try engine.scan(now: future))
            XCTAssertEqual(engine.apply(plan, now: future), .failed)
            try fm.removeItem(at: rules)
            let moved = engine.home.appendingPathComponent("moved")
            try fm.moveItem(at: root, to: moved)
            try fm.createSymbolicLink(at: root, withDestinationURL: moved)
            XCTAssertTrue(try engine.scan(now: future).unavailable.contains(.npm))
            XCTAssertEqual(engine.apply(plan, now: future), .skipped(1))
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
            XCTAssertEqual(engine.apply(stale, now: future), .failed)
            XCTAssertTrue(fm.fileExists(atPath: file.path))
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
