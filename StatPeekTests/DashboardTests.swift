import AppKit
import XCTest

final class DashboardTests: XCTestCase {
    @MainActor func testDailyCacheCareDoesNotChangeManualCleanupOrLoginSettings() throws {
        let controller = SettingsViewController()
        let views = descendants(controller.view)
        let button = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "dashboard-settings" } as? NSButton)
        XCTAssertTrue(button.isEnabled)
        XCTAssertNotNil(button.action)
        XCTAssertEqual(controller.settingsMenu(enabled: false).items.first?.state, .off)
        let enabled = controller.settingsMenu(enabled: true)
        XCTAssertEqual(enabled.items.first?.state, .on)
        XCTAssertEqual(enabled.items.first?.title, "每天 04:30 清理开发缓存")
        XCTAssertNotNil(enabled.item(withTitle: "查看上次清理日志…"))
        XCTAssertTrue(enabled.items.contains { $0.title.contains("ZY的App工坊") })
        XCTAssertEqual(enabled.items.last?.view?.accessibilityIdentifier(), "settings-signature")
        XCTAssertNotNil(enabled.item(withTitle: "仅在 StatPeek 运行时执行，错过后补做"))
        XCTAssertNil(enabled.item(withTitle: "允许 StatPeek 在后台运行…"))
        XCTAssertEqual(CacheCare.command(["--daily-cache-care"]), 64)
        XCTAssertNil(CacheCare.command([]))
        XCTAssertEqual(CacheCare.command(["--daily-cache-care", "/tmp"]), 64)
        for id in ["space-cleanup", "memory-cleanup", "launch-at-login"] {
            let other = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == id } as? NSButton)
            XCTAssertNotEqual(other.action, button.action)
        }
    }

    func testCareWindowsUseLocal0430AndSkipMissedDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let formatter = ISO8601DateFormatter()
        let due = try XCTUnwrap(formatter.date(from: "2026-03-08T04:30:00-07:00"))
        let before = CacheCareWindow(now: due.addingTimeInterval(-1), calendar: calendar)
        let after = CacheCareWindow(now: due, calendar: calendar)
        XCTAssertEqual(before.next, due)
        XCTAssertEqual(after.start, due)
        XCTAssertEqual(before.next.timeIntervalSince(before.start), 23 * 3600)
        XCTAssertFalse(before.due(lastRun: before.start))
        XCTAssertTrue(after.due(lastRun: before.start))
        XCTAssertTrue(after.due(lastRun: due.addingTimeInterval(-10 * 86400)))
        XCTAssertFalse(after.due(lastRun: due))
        XCTAssertFalse(after.due(lastRun: due.addingTimeInterval(5)))
    }

    @MainActor func testCareOnlyWhenEnabledAndOncePerWindowAcrossLaunches() async throws {
        let suite = "StatPeek.cache-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let schedule = CacheCareSchedule(defaults: defaults, operation: { true })
        schedule.reschedule()
        XCTAssertFalse(schedule.running)
        schedule.enabled = true
        XCTAssertTrue(schedule.running)
        schedule.reschedule()
        for _ in 0..<100 where schedule.running { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(schedule.running)
        let restarted = CacheCareSchedule(defaults: defaults, operation: { true })
        XCTAssertTrue(restarted.enabled)
        restarted.reschedule()
        XCTAssertFalse(restarted.running)
        XCTAssertEqual(restarted.shouldTerminate(), .terminateNow)
        restarted.enabled = false
        schedule.reschedule()
        XCTAssertFalse(schedule.enabled)
    }

    func testMeasuredDeltaIsIndependentOfEstimate() {
        var samples = [1200, 4200].makeIterator()
        let result = SpaceCleanup.perform(sample: {
            samples.next().map { DiskSample(date: Date(), availableBytes: Int64($0), volumeID: "fixture") }
        }, run: { .completed })
        XCTAssertEqual(result.delta, 3000)
        XCTAssertTrue(result.summary.hasPrefix("磁盘净增 3.0K"))
    }

    @MainActor
    func testCleanupRequiresPreviewAndConfirmation() async throws {
        let home = try isolatedCleanupHome()
        let root = home.appendingPathComponent(DiskCleanup.Kind.simulator.directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(repeating: 2, count: 16384).write(to: root.appendingPathComponent("CoreSimulator.prev.log"))
        let settings = SettingsViewController()
        let presenter = DashboardPresentationController(contentViewController: settings, observesOutsideEvents: false)
        presenter.panel.ignoresMouseEvents = true
        let screen = PresentationTests.fixtureScreen
        presenter.toggle(anchor: NSRect(x: screen.midX, y: screen.maxY, width: 70, height: 22),
                         visibleFrame: screen, activate: false)
        defer { presenter.close() }
        settings.scanDisk = { try DiskCleanup(home: home).scan(now: .now.addingTimeInterval(31 * 86400)) }
        settings.scanQuick = { try DiskCleanup(home: home).quickScan(now: .now.addingTimeInterval(31 * 86400)) }
        var count = 0
        settings.runCleanup = { plan in
            count += 1
            XCTAssertEqual(plan.items.count, 1)
            XCTAssertEqual(plan.source, .quick)
            XCTAssertTrue(plan.selectionConfirmed)
            return SpaceCleanup.Report(delta: 468_000_000, seconds: 7.1, outcome: .completed)
        }
        let views = descendants(settings.view)
        let button = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "space-cleanup" } as? NSButton)
        let status = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "cleanup-status" } as? NSTextField)
        XCTAssertFalse(button.isEnabled)
        settings.inspectDisk()
        settings.inspectDisk()
        for _ in 0..<200 where !button.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(status.stringValue.contains("16.4KB"))
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
        XCTAssertEqual(count, 0)
        let child = try XCTUnwrap(presenter.panel.childWindows?.first(where: { $0.isVisible }))
        child.ignoresMouseEvents = true
        for _ in 0..<300 where !button.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(descendants(child.contentView!).contains { $0.accessibilityIdentifier() == "cleanup-item" })
        let category = try XCTUnwrap(descendants(child.contentView!).first { $0.accessibilityIdentifier() == "quick-category" } as? NSButton)
        XCTAssertTrue(category.sendAction(category.action, to: category.target))
        let confirm = try XCTUnwrap(descendants(child.contentView!).first { $0.accessibilityIdentifier() == "confirm-cleanup" } as? NSButton)
        XCTAssertFalse(confirm.isEnabled)
        let toggle = try XCTUnwrap(descendants(child.contentView!).first { $0.accessibilityIdentifier() == "cleanup-item" } as? NSButton)
        toggle.state = .on
        XCTAssertTrue(toggle.sendAction(toggle.action, to: toggle.target))
        XCTAssertTrue(confirm.isEnabled)
        XCTAssertTrue(confirm.sendAction(confirm.action, to: confirm.target))
        XCTAssertEqual(count, 0)
        let final = try XCTUnwrap(descendants(child.contentView!).first { $0.accessibilityIdentifier() == "confirm-cleanup" } as? NSButton)
        XCTAssertTrue(final !== confirm)
        for _ in 0..<2 { XCTAssertTrue(final.sendAction(final.action, to: final.target)) }
        XCTAssertFalse(button.isEnabled)
        XCTAssertEqual(status.stringValue, "清理中…")
        for _ in 0..<100 where count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(count, 1)
        XCTAssertFalse(button.isEnabled)
        try isolated { settings.update(snapshot: MetricSnapshot(), selection: MetricSelection(defaults: $0)) }
        XCTAssertEqual(status.stringValue, "磁盘净增 468.0M · 7.1 秒\n磁盘清理完成")
        assertLabelsFit(in: settings.view)
    }

    @MainActor
    func testMoleFromDetailsShowsNewPlanAndRequiresConfirmation() async throws {
        let home = try isolatedCleanupHome()
        let root = home.appendingPathComponent(DiskCleanup.Kind.metadata.directory)
        let file = root.appendingPathComponent(String(repeating: "f", count: 32) + ".json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(repeating: 42, count: 16384).write(to: file)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gradle/caches"), withIntermediateDirectories: true)
        let settings = SettingsViewController()
        let presenter = DashboardPresentationController(contentViewController: settings, observesOutsideEvents: false)
        presenter.panel.ignoresMouseEvents = true
        let screen = PresentationTests.fixtureScreen
        presenter.toggle(anchor: NSRect(x: screen.midX, y: screen.maxY, width: 70, height: 22),
                         visibleFrame: screen, activate: false)
        defer { presenter.close() }
        settings.scanDisk = { try DiskCleanup(home: home).scan() }
        settings.scanWithMole = { throw MolePreview.Failure.missing }
        var calls = 0
        settings.runCleanup = { plan in
            calls += 1
            XCTAssertEqual(plan.items.map(\.name), [file.lastPathComponent])
            return .init(delta: nil, seconds: 0, outcome: .completed)
        }
        func button(_ view: NSView, _ name: String) throws -> NSButton {
            try XCTUnwrap(descendants(view).first { $0.accessibilityIdentifier() == name } as? NSButton)
        }
        func press(_ button: NSButton) {
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(button.sendAction(button.action, to: button.target))
        }
        let action = try button(settings.view, "space-cleanup")
        let info = try button(settings.view, "cleanup-details")
        settings.inspectDisk()
        for _ in 0..<200 where !info.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(info.isHidden)
        press(info)
        let child = try XCTUnwrap(presenter.panel.childWindows?.first(where: \.isVisible))
        child.ignoresMouseEvents = true
        let view = try XCTUnwrap(child.contentView)
        press(try button(view, "mole-preview"))
        for _ in 0..<200 where !info.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(try button(view, "confirm-cleanup").isEnabled)
        XCTAssertTrue(descendants(view).contains { ($0 as? NSTextField)?.stringValue.contains("Homebrew") == true })
        settings.scanWithMole = {
            try DiskCleanup(home: home).scan(now: .now.addingTimeInterval(31 * 86400), mole: mockMole(home, [file.path]))
        }
        press(try button(view, "mole-preview"))
        XCTAssertFalse(try button(view, "confirm-cleanup").isEnabled)
        for _ in 0..<200 where !action.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(descendants(view).contains { ($0 as? NSTextField)?.stringValue.contains("22.97GB") == true })
        XCTAssertTrue(descendants(view).contains { ($0 as? NSTextField)?.stringValue.contains("16.4KB") == true })
        XCTAssertEqual(calls, 0)
        XCTAssertFalse(try button(view, "confirm-cleanup").isEnabled)
        let toggle = try button(view, "cleanup-item")
        toggle.state = .on
        press(toggle)
        press(try button(view, "confirm-cleanup"))
        XCTAssertEqual(calls, 0)
        press(try button(view, "confirm-cleanup"))
        for _ in 0..<100 where calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor
    func testProtectedCacheRequiresSecondActionAndOnlyConfirmsChosenFile() throws {
        let home = try isolatedCleanupHome()
        let config = home.appendingPathComponent(".config/mole")
        let root = home.appendingPathComponent(DiskCleanup.Kind.go.directory + "/ab")
        defer { try? FileManager.default.removeItem(at: home) }
        for dir in [root, config] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("~/Library/Caches/go-build\n".utf8).write(to: config.appendingPathComponent("whitelist"))
        let key = String(repeating: "ab", count: 32)
        let line = Data("v1 \(key) \(key)                63206  1796558735496391000\n".utf8)
        for suffix in ["-a", "-d"] { try line.write(to: root.appendingPathComponent(key + suffix)) }
        let date = Date().addingTimeInterval(31 * 86400)
        let engine = DiskCleanup(home: home)
        XCTAssertTrue(try engine.scan(now: date).items.isEmpty)
        let plan = try engine.scan(now: date, mole: mockMole(home, []))
        XCTAssertEqual(plan.items.map(\.name), [key + "-a"])
        let review = CleanupReview(plan: plan)
        var confirmed = [DiskCleanup.Plan]()
        review.onConfirm = { confirmed.append($0) }
        func button(_ id: String) throws -> NSButton {
            try XCTUnwrap(descendants(review.view).first { $0.accessibilityIdentifier() == id } as? NSButton)
        }
        let toggle = try button("cleanup-item")
        XCTAssertEqual(toggle.state, .off)
        XCTAssertFalse(try button("confirm-cleanup").isEnabled)
        toggle.state = .on
        XCTAssertTrue(toggle.sendAction(toggle.action, to: toggle.target))
        let first = try button("confirm-cleanup")
        XCTAssertTrue(first.sendAction(first.action, to: first.target))
        XCTAssertEqual(review.reviewedSelection?.selectionConfirmed, false)
        XCTAssertTrue(confirmed.isEmpty)
        let second = try button("confirm-cleanup")
        XCTAssertEqual(second.title, "放行并清理")
        XCTAssertTrue(second.sendAction(second.action, to: second.target))
        XCTAssertTrue(second.sendAction(second.action, to: second.target))
        XCTAssertEqual(confirmed.count, 1)
        XCTAssertEqual(confirmed.first?.selectionConfirmed, true)
        XCTAssertEqual(confirmed.first?.items.map(\.name), [key + "-a"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(key + "-a").path))
    }

    @MainActor
    func testQuickGroupsOnlyNavigateAndKeepIndividualChoices() throws {
        let home = try isolatedCleanupHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let files: [(DiskCleanup.Kind, String)] = [(.simulator, "CoreSimulator.prev.log"), (.npm, "2026-01-12T11_10_01_345Z-debug-1.log")]
        for (kind, name) in files {
            let folder = home.appendingPathComponent(kind.directory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 8192).write(to: folder.appendingPathComponent(name))
        }
        let plan = try DiskCleanup(home: home).quickScan(now: .now.addingTimeInterval(31 * 86400))
        let review = CleanupReview(plan: plan)
        func buttons(_ id: String) -> [NSButton] {
            descendants(review.view).compactMap { $0 as? NSButton }.filter { $0.accessibilityIdentifier() == id }
        }
        func press(_ id: String, _ index: Int = 0) throws {
            let control = try XCTUnwrap(buttons(id).dropFirst(index).first)
            XCTAssertTrue(control.isEnabled && control.sendAction(control.action, to: control.target))
        }
        for i in 0...1 {
            XCTAssertEqual(buttons("quick-category").count, 2)
            try press("quick-category", i)
            XCTAssertEqual(buttons("cleanup-item").count, 1)
            let check = try XCTUnwrap(buttons("cleanup-item").first)
            XCTAssertEqual(check.state, .off)
            check.state = .on
            try press("cleanup-item")
            try press("rescan-cleanup")
        }
        try press("confirm-cleanup")
        XCTAssertEqual(review.reviewedSelection?.items.count, 2)
        XCTAssertEqual(review.reviewedSelection?.selectionConfirmed, false)
        try press("rescan-cleanup")
        try press("quick-category")
        XCTAssertEqual(buttons("cleanup-item").first?.state, .on)
        review.update(plan: plan)
        XCTAssertEqual(buttons("confirm-cleanup").first?.isEnabled, false)
    }

    @MainActor
    func testThreeCodexVolumesStayCompactAndReadOnly() throws {
        let fixture = URL(fileURLWithPath: "/Volumes/StatPeek-\(UUID().uuidString)", isDirectory: true)
        let notes = DiskCleanup.CodexLibrary.allCases.map { library in
            var note = DiskCleanup.Note(library.title, fixture.appendingPathComponent(library.rawValue, isDirectory: true),
                                        "3.2GB", "仅显示占用")
            note.isMediaLibrary = true
            return note
        }
        let plan = DiskCleanup.Plan(items: [], unavailable: [], protected: [], notes: notes, includesExternal: true)
        let review = CleanupReview(plan: .init(items: [], unavailable: [], protected: []))
        review.updateExternal(plan: plan)
        let views = descendants(review.view)
        let paths = views.compactMap { $0 as? NSTextField }.filter { $0.accessibilityIdentifier() == "protected-codex-path" }
        XCTAssertEqual(Set(paths.map(\.stringValue)), Set(notes.map(\.path)))
        XCTAssertEqual(paths.count, 3)
        XCTAssertTrue(paths.allSatisfy { $0.frame.maxY <= 165 })
        XCTAssertFalse(views.contains { $0.accessibilityIdentifier() == "cleanup-item" })
        let confirm = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "confirm-cleanup" } as? NSButton)
        XCTAssertFalse(confirm.isEnabled)
        XCTAssertEqual(plan.bytes, 0)
    }

    @MainActor
    func testExternalReviewIsExplicitAndDoesNotRefreshInternalSnapshot() throws {
        let first = DiskCleanup.Plan(items: [], unavailable: [], protected: [], checked: .now.advanced(by: .seconds(-240)), quick: true)
        let review = CleanupReview(plan: first)
        func control(_ id: String) throws -> NSControl {
            try XCTUnwrap(descendants(review.view).first { $0.accessibilityIdentifier() == id } as? NSControl)
        }
        func switchTo(_ index: Int) throws {
            let menu = try XCTUnwrap(try control("cleanup-volumes") as? NSSegmentedControl)
            XCTAssertTrue(menu.isEnabled)
            menu.selectedSegment = index
            XCTAssertTrue(menu.sendAction(menu.action, to: menu.target))
        }
        var requests = 0
        review.onRescan = { requests += 1 }
        try switchTo(1)
        XCTAssertEqual(requests, 0)
        let scan = try XCTUnwrap(try control("rescan-cleanup") as? NSButton)
        XCTAssertEqual(scan.title, "扫描外接盘")
        XCTAssertTrue(scan.sendAction(scan.action, to: scan.target))
        XCTAssertEqual(requests, 1)
        review.updateExternal(plan: nil, scanning: true)
        XCTAssertNil(review.plan)
        XCTAssertFalse(try control("cleanup-volumes").isEnabled)
        XCTAssertFalse(try control("confirm-cleanup").isEnabled)
        let result = DiskCleanup.Plan(items: [], unavailable: [], protected: [], includesExternal: true)
        review.updateExternal(plan: result)
        XCTAssertEqual(review.plan?.source, .external)
        XCTAssertFalse(try control("confirm-cleanup").isEnabled)
        try switchTo(0)
        XCTAssertEqual(review.plan?.checked, first.checked)
        try switchTo(1)
        XCTAssertEqual(review.plan?.checked, result.checked)
        review.updateExternal(plan: nil, failure: "连接已断开")
        XCTAssertNil(review.plan)
        XCTAssertTrue(descendants(review.view).contains { ($0 as? NSTextField)?.stringValue == "连接已断开" })
        XCTAssertFalse(try control("confirm-cleanup").isEnabled)
        try switchTo(0)
        XCTAssertEqual(review.plan?.checked, first.checked)
        XCTAssertEqual(requests, 1)
    }

    @MainActor
    func testSwitchVolumeAndRefreshDiscardHiddenChoices() throws {
        let home = try isolatedCleanupHome()
        let root = home.appendingPathComponent(DiskCleanup.Kind.npm.directory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        for i in 0...1 {
            try Data(repeating: 3, count: 4096).write(to: root.appendingPathComponent("2026-01-12T11_10_01_345Z-debug-\(i).log"))
        }
        let plan = try DiskCleanup(home: home).scan(now: .now.addingTimeInterval(31 * 86400))
        let review = CleanupReview(plan: plan)
        func control(_ id: String) throws -> NSControl {
            try XCTUnwrap(descendants(review.view).first { $0.accessibilityIdentifier() == id } as? NSControl)
        }
        func select() throws {
            let check = try XCTUnwrap(try control("cleanup-item") as? NSButton)
            XCTAssertEqual(check.state, .off)
            check.state = .on
            XCTAssertTrue(check.sendAction(check.action, to: check.target))
            XCTAssertTrue(try control("confirm-cleanup").isEnabled)
        }
        func change(_ i: Int) throws {
            let drives = try XCTUnwrap(try control("cleanup-volumes") as? NSSegmentedControl)
            drives.selectedSegment = i
            XCTAssertTrue(drives.sendAction(drives.action, to: drives.target))
            XCTAssertFalse(try control("confirm-cleanup").isEnabled)
        }
        try select()
        XCTAssertNil(review.reviewedSelection)
        try change(1)
        XCTAssertTrue(descendants(review.view).contains { ($0 as? NSTextField)?.stringValue == "外接盘尚未扫描" })
        XCTAssertFalse(descendants(review.view).contains { $0.accessibilityIdentifier() == "cleanup-item" })
        try change(0)
        try select()
        let verify = try control("confirm-cleanup")
        XCTAssertTrue(verify.sendAction(verify.action, to: verify.target))
        XCTAssertEqual(review.reviewedSelection?.items.count, 1)
        XCTAssertFalse(try control("cleanup-volumes").isEnabled)
        review.update(plan: plan)
        XCTAssertNil(review.reviewedSelection)
        XCTAssertFalse(try control("confirm-cleanup").isEnabled)
    }

    @MainActor
    func testDismissStopsManualScansAndKeepsPanelResult() async throws {
        let settings = SettingsViewController()
        let presenter = DashboardPresentationController(contentViewController: settings, observesOutsideEvents: false)
        presenter.panel.ignoresMouseEvents = true
        let screen = PresentationTests.fixtureScreen
        presenter.toggle(anchor: NSRect(x: screen.midX, y: screen.maxY, width: 70, height: 22),
                         visibleFrame: screen, activate: false)
        defer { presenter.close() }
        settings.scanDisk = { .init(items: [], unavailable: [], protected: []) }
        settings.inspectDisk()
        let views = descendants(settings.view)
        let button = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "cleanup-details" } as? NSButton)
        for _ in 0..<200 where !button.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        let quick = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "space-cleanup" } as? NSButton)
        for (native, viaClose) in [(true, true), (false, true), (true, false), (false, false)] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["10"]
            settings.scanWithMole = {
                try MolePreview.waitForPreview(process, timeout: 3)
                throw MolePreview.Failure.incomplete
            }
            settings.scanQuick = settings.scanWithMole
            let trigger = native ? quick : button
            XCTAssertTrue(trigger.sendAction(trigger.action, to: trigger.target))
            let child = try XCTUnwrap(presenter.panel.childWindows?.first(where: \.isVisible))
            child.ignoresMouseEvents = true
            if !native {
                let deep = try XCTUnwrap(descendants(child.contentView!).first { $0.accessibilityIdentifier() == "mole-preview" } as? NSButton)
                XCTAssertTrue(deep.sendAction(deep.action, to: deep.target))
            }
            for _ in 0..<100 where !process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(process.isRunning)
            XCTAssertFalse(button.isEnabled)
            if viaClose { presenter.panel.cancelOperation(nil) }
            else {
                let stop = try XCTUnwrap(descendants(child.contentView!).first { $0.accessibilityIdentifier() == "mole-preview" } as? NSButton)
                XCTAssertTrue(stop.sendAction(stop.action, to: stop.target))
                XCTAssertTrue(child.isVisible)
                presenter.panel.cancelOperation(nil)
            }
            for _ in 0..<100 where process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(process.isRunning)
            XCTAssertTrue(button.isEnabled)
            XCTAssertTrue(presenter.panel.isVisible)
            XCTAssertTrue(views.contains { ($0 as? NSTextField)?.stringValue == "点击快扫内置盘" })
        }
    }

    @MainActor
    func testEmptyPanelEnablesManualScanButFailedPanelRequiresRetry() async throws {
        let settings = SettingsViewController()
        let views = descendants(settings.view)
        let disk = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "space-cleanup" } as? NSButton)
        let info = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "cleanup-details" } as? NSButton)
        let label = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "cleanup-status" } as? NSTextField)
        for id in ["dashboard-settings", "space-cleanup", "memory-cleanup", "cleanup-details", "quit-app"] {
            let button = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == id } as? NSButton)
            XCTAssertNotNil(button.image)
            if #available(macOS 26, *) { XCTAssertEqual(button.bezelStyle, .glass) }
        }
        for fail in [true, false] {
            settings.scanDisk = {
                if fail { throw CocoaError(.fileReadNoPermission) }
                return .init(items: [], unavailable: [], protected: [])
            }
            settings.inspectDisk(force: true)
            for _ in 0..<100 where !info.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(disk.isEnabled, !fail)
            XCTAssertTrue(info.isEnabled)
            XCTAssertEqual(label.stringValue, fail ? "检查失败" : "点击快扫内置盘")
        }
    }

    @MainActor
    func testMemoryButtonRunsOnlyMemoryCleanupAndLocksBothActions() async throws {
        let settings = SettingsViewController()
        settings.runCleanup = { _ in XCTFail("Memory must not run disk cleanup"); return .init(delta: nil, seconds: 0, outcome: .failed) }
        settings.runMemoryCleanup = {
            var samples = [Int64(100_000_000), 300_000_000].makeIterator()
            return SpaceCleanup.performMemory(sample: { samples.next() }, run: { .completed })
        }
        let views = descendants(settings.view)
        let memory = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "memory-cleanup" } as? NSButton)
        let disk = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "space-cleanup" } as? NSButton)
        let status = try XCTUnwrap(views.first { $0.accessibilityIdentifier() == "memory-cleanup-status" } as? NSTextField)
        XCTAssertTrue(memory.sendAction(memory.action, to: memory.target))
        XCTAssertFalse(memory.isEnabled)
        XCTAssertFalse(disk.isEnabled)
        XCTAssertTrue(disk.sendAction(disk.action, to: disk.target))
        for _ in 0..<100 where !memory.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(disk.isEnabled)
        XCTAssertTrue(status.stringValue.hasPrefix("空闲内存净增 200.0M\n内存已清理"))
        assertLabelsFit(in: settings.view)
        for outcome in [SpaceCleanup.Outcome.cancelled, .failed] {
            let report = SpaceCleanup.performMemory(sample: { nil }, run: { outcome })
            XCTAssertTrue(report.summary.hasPrefix(outcome.memoryStatus))
        }
    }

    @MainActor
    func testIndependentWindowLayoutAndScrollAtDifferentScreenHeights() throws {
        _ = NSApplication.shared
        try isolated { defaults in
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("StatPeekLayoutTests-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            var store: DiskHistoryStore? = try DiskHistoryStore(url: directory.appendingPathComponent("history.sqlite"))
            let date = Date().addingTimeInterval(-2400)
            for (index, free) in [310, 308, 309, 306, 307, 312, 310, 311].enumerated() {
                try store!.append(DiskSample(date: date.addingTimeInterval(Double(index) * 300),
                                           availableBytes: Int64(free) * 1_000_000_000, volumeID: "synthetic-layout-test"))
            }
            let settings = SettingsViewController()
            defer {
                settings.updateDiskHistory(store: nil, nextRecordingDate: nil, error: nil)
                store = nil
            }
            let selection = MetricSelection(defaults: defaults)
            let snapshot = MetricSnapshot(readings: [.disk: "311.0G", .cpu: "100.0%", .memory: "100.0%", .gpu: "100.0%"],
                                          percentages: [.disk: 37.8, .cpu: 100, .memory: 100, .gpu: 100],
                                          disk: DiskCapacity(totalBytes: 500_000_000_000, availableBytes: 311_000_000_000))
            settings.update(snapshot: snapshot, selection: selection)
            settings.updateLoginItem(status: .enabled, error: nil)
            settings.updateDiskHistory(store: store, nextRecordingDate: date.addingTimeInterval(2400), error: nil)
            let version = try XCTUnwrap(descendants(settings.view).first { $0.accessibilityIdentifier() == "app-version" } as? NSTextField)
            version.stringValue = "v0.3.9 (14)"
            let scroll = try XCTUnwrap(descendants(settings.view).compactMap { $0 as? NSScrollView }.first)
            let document = try XCTUnwrap(scroll.documentView)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                // Hidden independent windows never activate or receive desktop input.
                let window = NSWindow(contentRect: settings.view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.ignoresMouseEvents = true
                window.animationBehavior = .none
                window.setFrameOrigin(NSPoint(x: 30, y: 80))
                window.appearance = NSAppearance(named: appearance)
                window.contentView = settings.view
                defer { window.contentView = nil; window.close() }
                for height: CGFloat in [1378, 736, 568, 448] {
                    settings.prepareToShow(availableHeight: height)
                    window.setContentSize(settings.view.frame.size)
                    XCTAssertFalse(window.isKeyWindow)
                    XCTAssertFalse(window.isMainWindow)
                    settings.view.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.04))
                    XCTAssertEqual(scroll.frame.minY, SettingsViewController.footerHeight, accuracy: 0.5)
                    XCTAssertEqual(scroll.frame.maxY, settings.view.bounds.height - SettingsViewController.headerHeight, accuracy: 0.5,
                                   "Window attachment must not resize the explicit scroll viewport a second time")
                    XCTAssertLessThanOrEqual(settings.view.frame.height, height)
                    XCTAssertEqual(scroll.hasVerticalScroller, document.frame.height > scroll.contentView.bounds.height + 0.5)
                    let maximumOffset = max(0, document.frame.height - scroll.contentView.bounds.height)
                    for (position, offset) in [("top", CGFloat.zero), ("middle", maximumOffset / 2), ("bottom", maximumOffset)] {
                        if maximumOffset == 0 && position != "top" { continue }
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        settings.update(snapshot: snapshot, selection: selection)
                        assertLabelsFit(in: settings.view)
                        XCTAssertEqual(scroll.contentView.bounds.origin.y, offset, accuracy: 0.5, "Refresh must preserve scroll position")
                        let footer = try XCTUnwrap(descendants(settings.view).first { $0.accessibilityIdentifier() == "quit-app" })
                        let footerFrame = settings.view.convert(footer.bounds, from: footer)
                        XCTAssertTrue(settings.view.bounds.contains(footerFrame))
                        XCTAssertLessThanOrEqual(footerFrame.maxY, scroll.frame.minY)
                        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
                        let image = try XCTUnwrap(settings.view.bitmapImageRepForCachingDisplay(in: settings.view.bounds))
                        settings.view.cacheDisplay(in: settings.view.bounds, to: image)
                        let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                        attachment.name = "Independent layout fixture - \(appearance.rawValue) - \(Int(height)) - \(position)"
                        attachment.lifetime = .keepAlways
                        add(attachment)
                    }
                }
                let measurements: [[String: Any]] = descendants(settings.view).compactMap { item in
                    guard let field = item as? NSTextField, !field.stringValue.isEmpty, let cell = field.cell else { return nil }
                    let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.bounds.width, height: 10000))
                    return ["text": field.stringValue, "frame": NSStringFromRect(field.frame),
                            "natural": NSStringFromSize(cell.cellSize), "needed": NSStringFromSize(needed)]
                }
                let measurement = XCTAttachment(data: try JSONSerialization.data(withJSONObject: measurements, options: [.prettyPrinted]), uniformTypeIdentifier: "public.json")
                measurement.name = "Independent text measurement - \(appearance.rawValue)"
                measurement.lifetime = .keepAlways
                add(measurement)
                settings.update(snapshot: MetricSnapshot(readings: [.disk: "采样中…", .cpu: "采样中…", .memory: "不可用", .gpu: "不可用"]), selection: selection)
                settings.updateDiskHistory(store: nil, nextRecordingDate: nil, error: "暂时无法读取磁盘剩余空间，历史记录已保留")
                settings.prepareToShow(availableHeight: 568)
                assertLabelsFit(in: settings.view)
                settings.update(snapshot: snapshot, selection: selection)
                settings.updateDiskHistory(store: store, nextRecordingDate: date.addingTimeInterval(2700), error: nil)
            }
        }
    }

    @MainActor
    func testDashboardFitsItsContentAndScrollsOnlyWhenScreenIsShort() throws {
        let settings = SettingsViewController()
        _ = settings.view
        let scroll = try XCTUnwrap(descendants(settings.view).compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        settings.fitToAvailableHeight(1400)
        XCTAssertFalse(scroll.hasVerticalScroller)
        XCTAssertEqual(scroll.contentView.bounds.height, document.frame.height, accuracy: 0.5)
        XCTAssertLessThan(settings.view.frame.height, 1400)
        settings.fitToAvailableHeight(600)
        XCTAssertLessThanOrEqual(settings.view.frame.height, 600)
        XCTAssertTrue(scroll.hasVerticalScroller)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 180))
        settings.fitToAvailableHeight(1400)
        XCTAssertFalse(scroll.hasVerticalScroller)
        XCTAssertEqual(scroll.contentView.bounds.origin, .zero)
        let quit = try XCTUnwrap(descendants(settings.view).first { $0.accessibilityIdentifier() == "quit-app" })
        XCTAssertFalse(quit.isDescendant(of: document), "Footer actions must remain reachable when content scrolls")
    }

    func testCapacityRejectsInvalidInputsAndKeepsTheWholeSnapshotConsistent() throws {
        for (total, available): (Int64, Int64) in [(0, 0), (-1, 0), (100, -1), (100, 101)] {
            XCTAssertNil(DiskCapacity(totalBytes: total, availableBytes: available))
        }
        let capacity = try XCTUnwrap(DiskCapacity(totalBytes: 1_000, availableBytes: 250))
        XCTAssertEqual(capacity.usedBytes, 750)
        XCTAssertEqual(capacity.usedPercentage, 75)
        XCTAssertEqual(DiskCapacity(totalBytes: Int64.max, availableBytes: 0)?.usedBytes, Int64.max)
        XCTAssertEqual(DiskCapacity(totalBytes: 100, availableBytes: 100)?.usedPercentage, 0)
    }

    func testCustomColorNormalizesAndPersistsOnlyItsOwnMetric() throws {
        try isolated { defaults in
            defaults.set(["disk": "neutral", "cpu": "orange", "memory": "purple", "gpu": "green"], forKey: "metricColors")
            let selection = MetricSelection(defaults: defaults)
            let color = try XCTUnwrap(MetricColor(rawValue: "#12abEF"))
            XCTAssertEqual(color.rawValue, "#12ABEF")
            selection.setColor(color, for: .cpu)
            selection.toggle(.cpu)
            let restored = MetricSelection(defaults: defaults)
            XCTAssertEqual(restored.color(for: .cpu), color)
            XCTAssertEqual(restored.color(for: .disk), .neutral)
            XCTAssertEqual(restored.color(for: .memory), .purple)
            XCTAssertEqual(restored.color(for: .gpu), .green)
            XCTAssertFalse(restored.selected.contains(.cpu))
            restored.setColor(.custom("#invalid"), for: .cpu)
            XCTAssertEqual(restored.color(for: .cpu), color)
        }
        for invalid in ["#000", "#GGGGGG", "1234567", "#１２３４５６", "#12345678"] { XCTAssertNil(MetricColor(rawValue: invalid)) }
    }

    func testPrototypeCustomColorMigrationAndCurrentPreferencePrecedence() throws {
        try isolated { defaults in
            let legacy: [String: Any] = ["visibleMetrics": ["gpu"], "metricColors": ["gpu": "#1280AF", "cpu": "red"]]
            XCTAssertEqual(MetricSelection(defaults: defaults, legacyDefaults: legacy).color(for: .gpu).rawValue, "#1280AF")
            XCTAssertEqual(MetricSelection(defaults: defaults).selected, [.gpu])
            defaults.set(["cpu": "blue"], forKey: "metricColors")
            XCTAssertEqual(MetricSelection(defaults: defaults, legacyDefaults: legacy).color(for: .cpu), .blue)
        }
    }

    @MainActor
    func testColorWellsInitializeWithoutWritingAndCommitOnlyTheirOwnMetric() throws {
        _ = NSApplication.shared
        try isolated { defaults in
            let selection = MetricSelection(defaults: defaults)
            let settings = SettingsViewController()
            var changes: [Metric] = []
            settings.onColor = { metric, color in changes.append(metric); selection.setColor(color, for: metric) }
            settings.update(snapshot: MetricSnapshot(), selection: selection)
            let cpu = try XCTUnwrap(descendants(settings.view).first { $0.accessibilityIdentifier() == "color-cpu" } as? MetricColorButton)
            let gpu = try XCTUnwrap(descendants(settings.view).first { $0.accessibilityIdentifier() == "color-gpu" } as? MetricColorButton)
            XCTAssertTrue(changes.isEmpty, "Initial rendering must not write preferences")
            cpu.color = NSColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 1)
            settings.update(snapshot: MetricSnapshot(), selection: selection)
            XCTAssertEqual(MetricColor(nsColor: cpu.color)?.rawValue, "#336699", "Live metric refresh must preserve an in-progress picker edit")
            XCTAssertTrue(cpu.sendAction(cpu.action, to: cpu.target))
            XCTAssertEqual(selection.color(for: .cpu).rawValue, "#336699")
            selection.toggle(.cpu)
            settings.update(snapshot: MetricSnapshot(), selection: selection)
            XCTAssertLessThan(cpu.alphaValue, 1)
            XCTAssertEqual(MetricColor(nsColor: cpu.color)?.rawValue, "#336699", "Deemphasizing the native well must not replace the stored or picker color")
            XCTAssertEqual(changes, [.cpu])
            gpu.color = NSColor(srgbRed: 1, green: 0, blue: 0.5, alpha: 1)
            XCTAssertTrue(gpu.sendAction(gpu.action, to: gpu.target))
            XCTAssertEqual(MetricSelection(defaults: defaults).color(for: .gpu).rawValue, "#FF0080")
            XCTAssertEqual(selection.color(for: .cpu).rawValue, "#336699")
            selection.toggle(.cpu)
            settings.update(snapshot: MetricSnapshot(), selection: selection)
            XCTAssertEqual(cpu.alphaValue, 1)
            XCTAssertEqual(changes, [.cpu, .gpu])
        }
    }

    @MainActor
    func testRefreshPreservesScrollAndUncheckedPreviewAndUnavailableProgress() throws {
        try isolated { defaults in
            let selection = MetricSelection(defaults: defaults)
            selection.toggle(.gpu)
            let settings = SettingsViewController()
            let snapshot = MetricSnapshot(readings: [.gpu: "不可用", .cpu: "25.0%"], percentages: [.cpu: 25])
            settings.update(snapshot: snapshot, selection: selection)
            let scroll = try XCTUnwrap(descendants(settings.view).compactMap { $0 as? NSScrollView }.first)
            let document = try XCTUnwrap(scroll.documentView)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
            let origin = scroll.contentView.bounds.origin
            settings.update(snapshot: snapshot, selection: selection)
            XCTAssertTrue(scroll.documentView === document)
            XCTAssertEqual(scroll.contentView.bounds.origin, origin)
            let reading = try XCTUnwrap(descendants(document).first { $0.accessibilityIdentifier() == "reading-gpu" } as? NSTextField)
            XCTAssertEqual(reading.stringValue, "不可用")
            let progress = try XCTUnwrap(descendants(document).first { $0.accessibilityIdentifier() == "progress-gpu" } as? MetricProgressView)
            XCTAssertNil(progress.validPercentage)
            for invalid in [Double.nan, .infinity, -1, 101] { progress.percentage = invalid; XCTAssertNil(progress.validPercentage) }
            progress.percentage = 0
            XCTAssertEqual(progress.validPercentage, 0)
            progress.percentage = 100
            XCTAssertEqual(progress.validPercentage, 100)
        }
    }

    @MainActor
    func testExtremeCustomColorsPaintVisibleProgressAndUnknownDoesNotPaint() throws {
        for (appearanceName, background, chosen) in [(NSAppearance.Name.aqua, NSColor.white, NSColor.white),
                                                     (.darkAqua, NSColor.black, NSColor.black)] {
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            let progress = MetricProgressView(frame: NSRect(x: 0, y: 0, width: 120, height: 8))
            progress.color = chosen
            let window = NSWindow(contentRect: progress.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.contentView = progress
            defer { window.contentView = nil; window.close() }
            func pixels(_ percentage: Double?) throws -> [Double] {
                progress.percentage = percentage
                progress.layoutSubtreeIfNeeded()
                // The native progress view transitions between values; unlike the
                // former immediate painter, its final pixels settle after tracking.
                RunLoop.main.run(until: Date().addingTimeInterval(0.35))
                let bitmap = try XCTUnwrap(progress.bitmapImageRepForCachingDisplay(in: progress.bounds))
                appearance.performAsCurrentDrawingAppearance {
                    progress.cacheDisplay(in: progress.bounds, to: bitmap)
                }
                let base = background.usingColorSpace(.deviceRGB)!.redComponent
                return (0..<bitmap.pixelsHigh).flatMap { y in (0..<bitmap.pixelsWide).map { x in
                    let pixel = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                    return Double(pixel.redComponent * pixel.alphaComponent + base * (1 - pixel.alphaComponent))
                } }
            }
            let unknown = try pixels(nil)
            let zero = try pixels(0)
            let half = try pixels(50)
            let full = try pixels(100)
            func changed(_ a: [Double], _ b: [Double]) -> Int { zip(a, b).filter { abs($0 - $1) > 0.02 }.count }
            XCTAssertGreaterThan(changed(unknown, zero), 50, "Known zero paints the neutral track")
            XCTAssertGreaterThan(changed(zero, half), 50, "An extreme custom color must remain visible on the track")
            XCTAssertGreaterThan(changed(half, full), 50)
            XCTAssertEqual(try pixels(.nan), unknown)
        }
    }

    @MainActor
    private func assertLabelsFit(in root: NSView, file: StaticString = #filePath, line: UInt = #line) {
        for item in descendants(root) {
            guard let field = item as? NSTextField, !field.stringValue.isEmpty, let cell = field.cell else { continue }
            let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.bounds.width, height: 10000))
            XCTAssertLessThanOrEqual(size.width, field.bounds.width + 0.5, "Truncated width: \(field.stringValue)", file: file, line: line)
            XCTAssertLessThanOrEqual(size.height, field.bounds.height + 0.5, "Truncated height: \(field.stringValue)", file: file, line: line)
        }
        for parent in [root] + descendants(root) {
            let labels = parent.subviews.compactMap { $0 as? NSTextField }.filter { !$0.stringValue.isEmpty }
            for (index, label) in labels.enumerated() {
                for other in labels.dropFirst(index + 1) {
                    XCTAssertFalse(label.frame.intersects(other.frame), "Overlapping labels: \(label.stringValue) / \(other.stringValue)", file: file, line: line)
                }
            }
            guard let symbol = parent.subviews.compactMap({ $0 as? ModuleSymbolView }).first,
                  let title = labels.first(where: { Metric.allCases.map(\.title).contains($0.stringValue) }) else { continue }
            XCTAssertEqual(symbol.frame.midY, title.frame.midY, accuracy: 0.5, file: file, line: line)
            XCTAssertEqual(title.frame.minX - symbol.frame.maxX, 4, accuracy: 0.5, file: file, line: line)
        }
    }

    @MainActor
    private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

    private func isolated(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "StatPeekDashboardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }
}
