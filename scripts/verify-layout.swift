import AppKit

// A standalone rendering fixture: it never activates, becomes key, or posts input events.
@main
struct LayoutVerification {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = SettingsViewController()
        if let path = ProcessInfo.processInfo.environment["STATPEEK_FIXTURE_APP_PATH"] {
            controller.applicationIcon = NSWorkspace.shared.icon(forFile: path)
        }
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in
            MainActor.assumeIsolated {
                do { try render(controller: controller) } catch {
                    FileHandle.standardError.write(Data("\(error)\n".utf8))
                    Darwin.exit(1)
                }
                Darwin.exit(0)
            }
        }
        app.run()
    }

    @MainActor
    static func render(controller: SettingsViewController) throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "StatPeekIndependentLayout.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var store: DiskHistoryStore? = try DiskHistoryStore(url: output.appendingPathComponent("fixture.sqlite"))
        let start = Date().addingTimeInterval(-2400)
        for (index, free) in [310, 308, 309, 306, 307, 312, 310, 311].enumerated() {
            try store!.append(DiskSample(date: start.addingTimeInterval(Double(index) * 300),
                                        availableBytes: Int64(free) * 1_000_000_000, volumeID: "synthetic-independent-layout"))
        }
        defer {
            controller.updateDiskHistory(store: nil, nextRecordingDate: nil, error: nil)
            store = nil
        }
        let selection = MetricSelection(defaults: defaults)
        let snapshot = MetricSnapshot(readings: [.disk: "311.0G", .cpu: "100.0%", .memory: "100.0%", .gpu: "100.0%"],
                                      percentages: [.disk: 37.8, .cpu: 100, .memory: 100, .gpu: 100],
                                      disk: DiskCapacity(totalBytes: 500_000_000_000, availableBytes: 311_000_000_000))
        controller.update(snapshot: snapshot, selection: selection)
        controller.updateLoginItem(status: .enabled, error: nil)
        controller.updateDiskHistory(store: store, nextRecordingDate: start.addingTimeInterval(2700), error: nil)
        let home = output.appendingPathComponent("sandbox")
        let logs = home.appendingPathComponent(DiskCleanup.Kind.npm.directory)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(repeating: 42, count: 4_200_000).write(to: logs.appendingPathComponent("2026-01-12T11_10_01_345Z-debug-0.log"))
        controller.scanDisk = { try DiskCleanup(home: home).scan(now: .now.addingTimeInterval(31 * 86400)) }
        controller.runCleanup = { _ in fatalError("Review must not perform a cleanup") }
        controller.inspectDisk()
        let deadline = Date().addingTimeInterval(5)
        let ready = descendants(controller.view).first { $0.accessibilityIdentifier() == "space-cleanup" } as! NSButton
        while !ready.isEnabled && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        precondition(ready.isEnabled, "Expected a checked candidate")
        let fields = descendants(controller.view).compactMap { $0 as? NSTextField }
        fields.first { $0.accessibilityIdentifier() == "app-version" }?.stringValue = ProcessInfo.processInfo.environment["STATPEEK_FIXTURE_VERSION"] ?? "测试夹具"
        let scroll = descendants(controller.view).compactMap { $0 as? NSScrollView }.first!
        let document = scroll.documentView!
        let historyRange = descendants(controller.view).compactMap { $0 as? NSSegmentedControl }
            .first { $0.accessibilityIdentifier() == "history-range" }!
        guard let target = NSScreen.screens.dropFirst().first(where: {
            !$0.frame.intersects(NSScreen.screens[0].frame) && $0.visibleFrame.height > 960 && $0.visibleFrame.width > 1100
        }) else { fatalError("An independent extended display is required") }
        let origin = target.visibleFrame.origin
        if CommandLine.arguments.contains("--mole") {
            controller.scanDisk = { try DiskCleanup().scan() }
            controller.inspectDisk(force: true)
            let presentation = DashboardPresentationController(contentViewController: controller, observesOutsideEvents: false)
            let window = presentation.panel
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
            window.appearance = NSAppearance(named: .aqua)
            defer { presentation.close(); controller.dashboardClosed() }
            controller.prepareToShow(availableHeight: 1378)
            let area = NSRect(x: origin.x + 535, y: origin.y + 40, width: 430, height: controller.view.frame.height + 12)
            let anchor = NSRect(x: origin.x + 745, y: area.maxY, width: 107, height: 24)
            presentation.toggle(anchor: anchor, visibleFrame: area, activate: false)
            func capture(_ number: Int, _ name: String, _ panel: NSWindow) throws {
                panel.ignoresMouseEvents = true
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                precondition(!panel.isKeyWindow && !panel.isMainWindow && !NSApp.isActive)
                precondition(target.visibleFrame.contains(panel.frame))
                let state: [String: Any] = ["sequence": number, "name": name, "window": panel.windowNumber]
                try JSONSerialization.data(withJSONObject: state).write(to: output.appendingPathComponent("state.json"), options: .atomic)
                let ack = output.appendingPathComponent("ack-\(number)")
                let timeout = Date().addingTimeInterval(10)
                while !FileManager.default.fileExists(atPath: ack.path), Date() < timeout {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                precondition(FileManager.default.fileExists(atPath: ack.path))
            }
            func button(_ view: NSView, _ name: String) -> NSButton {
                descendants(view).first { $0.accessibilityIdentifier() == name } as! NSButton
            }
            let info = button(controller.view, "cleanup-details")
            let limit = Date().addingTimeInterval(15)
            while !info.isEnabled && Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            try capture(1, "quick", window)
            let begin = Date()
            precondition(info.sendAction(info.action, to: info.target))
            let child = window.childWindows!.first(where: \.isVisible)!
            let deep = button(child.contentView!, "mole-preview")
            precondition(deep.sendAction(deep.action, to: deep.target))
            precondition(!button(child.contentView!, "confirm-cleanup").isEnabled)
            try capture(2, "scanning", child)
            while !info.isEnabled && Date().timeIntervalSince(begin) < 225 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            }
            try capture(3, "result", child)
            precondition(descendants(child.contentView!).contains { ($0 as? NSTextField)?.stringValue.contains("Mole 预扫描") == true })
            let elapsed = Date().timeIntervalSince(begin)
            let status = fields.first { $0.accessibilityIdentifier() == "cleanup-status" }!.stringValue
            precondition(status.hasPrefix("内置盘"))

            let selector = descendants(child.contentView!).first { $0.accessibilityIdentifier() == "cleanup-volumes" } as! NSSegmentedControl
            precondition(selector.selectedSegment == 0 && selector.label(forSegment: 1) == "外接盘 · 未扫描")
            selector.selectedSegment = 1
            precondition(selector.sendAction(selector.action, to: selector.target))
            precondition(!button(child.contentView!, "confirm-cleanup").isEnabled)
            try capture(4, "external", child)
            precondition(button(child.contentView!, "mole-preview").title == "同时扫描两盘")
            precondition(button(child.contentView!, "rescan-cleanup").title == "扫描外接盘")
            precondition(!descendants(child.contentView!).contains { $0.accessibilityIdentifier() == "cleanup-item" })
            let both = CommandLine.arguments.contains("--include-external")
            var reviewedExternal = false
            if both {
                let separate = button(child.contentView!, "rescan-cleanup")
                precondition(separate.sendAction(separate.action, to: separate.target))
                precondition(!button(child.contentView!, "confirm-cleanup").isEnabled)
                let end = Date().addingTimeInterval(45)
                while !info.isEnabled && Date() < end {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                }
                precondition(info.isEnabled && fields.first { $0.accessibilityIdentifier() == "cleanup-status" }!.stringValue == status)
                precondition(descendants(child.contentView!).contains { ($0 as? NSTextField)?.stringValue == "外接盘清理" })
                precondition(!button(child.contentView!, "confirm-cleanup").isEnabled)
                try capture(10, "external-only", child)
                let expand = button(child.contentView!, "mole-preview")
                precondition(expand.sendAction(expand.action, to: expand.target))
                let deadline = Date().addingTimeInterval(240)
                while !info.isEnabled && Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
                }
                let drives = descendants(child.contentView!).compactMap { $0 as? NSSegmentedControl }.first!
                precondition(drives.selectedSegment == 1 && drives.label(forSegment: 1)?.contains("可选") == true)
                try capture(9, "both", child)
                if let check = descendants(child.contentView!).compactMap({ $0 as? NSButton }).first(where: {
                    $0.accessibilityIdentifier() == "cleanup-item" && $0.accessibilityHelp()?.contains("仅本次") == true
                }) {
                    precondition(check.state == .off)
                    check.state = .on
                    precondition(check.sendAction(check.action, to: check.target))
                    let verify = button(child.contentView!, "confirm-cleanup")
                    precondition(verify.isEnabled && verify.sendAction(verify.action, to: verify.target))
                    precondition(button(child.contentView!, "confirm-cleanup").title == "放行并清理")
                    try capture(8, "external-review", child)
                    let back = button(child.contentView!, "rescan-cleanup")
                    precondition(back.sendAction(back.action, to: back.target))
                    reviewedExternal = true
                }
            }
            let internalDrive = descendants(child.contentView!).first { $0.accessibilityIdentifier() == "cleanup-volumes" } as! NSSegmentedControl
            internalDrive.selectedSegment = 0
            precondition(internalDrive.sendAction(internalDrive.action, to: internalDrive.target))
            precondition(!button(child.contentView!, "confirm-cleanup").isEnabled)
            var checkedException = false
            if let check = descendants(child.contentView!).compactMap({ $0 as? NSButton }).first(where: {
                $0.accessibilityIdentifier() == "cleanup-item" && $0.accessibilityHelp()?.contains("仅本次") == true
            }) {
                precondition(check.state == .off && !button(child.contentView!, "confirm-cleanup").isEnabled)
                check.state = .on
                precondition(check.sendAction(check.action, to: check.target))
                try capture(5, "selected", child)
                let verify = button(child.contentView!, "confirm-cleanup")
                precondition(verify.isEnabled && verify.sendAction(verify.action, to: verify.target))
                precondition(button(child.contentView!, "confirm-cleanup").title == "放行并清理")
                try capture(6, "review", child)
                let cancel = button(child.contentView!, "cancel-review")
                precondition(cancel.sendAction(cancel.action, to: cancel.target))
                checkedException = true
            }
            if checkedException { try capture(7, "dashboard", window) }
            let report: [String: Any] = ["seconds": elapsed, "confirmed": false, "reviewedException": checkedException,
                                         "internalStatus": status, "scannedExternal": both, "reviewedExternal": reviewedExternal]
            try JSONSerialization.data(withJSONObject: report).write(to: output.appendingPathComponent("result.json"))
            return
        }
        var states: [[String: Any]] = []
        var sequence = 0
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let presentation = DashboardPresentationController(contentViewController: controller, observesOutsideEvents: false)
            presentation.onClose = { controller.stopSymbolMotion() }
            let window = presentation.panel
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
            window.appearance = NSAppearance(named: appearance)
            defer { presentation.close(); window.contentViewController = nil; window.close() }
            for limit: CGFloat in [1378, 736, 568, 448] {
                presentation.close()
                controller.prepareToShow(availableHeight: limit)
                let area = NSRect(x: origin.x + 535, y: origin.y + 40, width: 430, height: controller.view.frame.height + 12)
                let anchor = NSRect(x: origin.x + 745, y: area.maxY, width: 107, height: 24)
                presentation.toggle(anchor: anchor, visibleFrame: area, activate: false)
                precondition(target.visibleFrame.contains(window.frame))
                let maximumOffset = max(0, document.frame.height - scroll.contentView.bounds.height)
                for (position, offset) in [("top", CGFloat.zero), ("middle", maximumOffset / 2), ("bottom", maximumOffset)] {
                    if maximumOffset == 0 && position != "top" { continue }
                    let rangeIndex = position == "middle" ? 1 : position == "bottom" ? 2 : 0
                    historyRange.selectedSegment = rangeIndex
                    precondition(historyRange.sendAction(historyRange.action, to: historyRange.target))
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    controller.update(snapshot: snapshot, selection: selection)
                    controller.view.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.25))
                    precondition(!window.isKeyWindow && !window.isMainWindow)
                    let appInForeground = NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
                    precondition(!appInForeground, "The fixture must not replace the user's foreground app")
                    precondition(abs(scroll.contentView.bounds.origin.y - offset) < 0.5)
                    precondition(historyRange.selectedSegment == rangeIndex, "Refresh changed the selected history range")
                    sequence += 1
                    let name = "\(appearance == .aqua ? "light" : "dark")-\(Int(limit))-\(position)"
                    let state: [String: Any] = ["sequence": sequence, "name": name, "window": window.windowNumber,
                                               "limit": limit, "actual_height": controller.view.frame.height,
                                               "document_height": document.frame.height, "viewport_height": scroll.contentView.bounds.height,
                                               "scrolling": scroll.hasVerticalScroller, "offset": scroll.contentView.bounds.origin.y,
                                               "history_range_index": historyRange.selectedSegment,
                                               "is_key": window.isKeyWindow, "is_main": window.isMainWindow,
                                               "app_in_foreground": appInForeground, "ignores_mouse": window.ignoresMouseEvents]
                    try JSONSerialization.data(withJSONObject: state).write(to: output.appendingPathComponent("state.json"), options: .atomic)
                    let acknowledgement = output.appendingPathComponent("ack-\(sequence)")
                    let timeout = Date().addingTimeInterval(15)
                    while !FileManager.default.fileExists(atPath: acknowledgement.path), Date() < timeout {
                        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                    }
                    precondition(FileManager.default.fileExists(atPath: acknowledgement.path), "Screenshot driver did not acknowledge")
                    states.append(state)
                    if limit == 1378 {
                        let button = descendants(controller.view).compactMap { $0 as? NSButton }
                            .first { $0.accessibilityIdentifier() == "cleanup-details" }!
                        precondition(button.sendAction(button.action, to: button.target))
                        RunLoop.main.run(until: Date().addingTimeInterval(0.20))
                        let child = window.childWindows!.first(where: \.isVisible)!
                        child.ignoresMouseEvents = true
                        precondition(target.visibleFrame.contains(child.frame) && !NSApp.isActive)
                        precondition(descendants(child.contentView!).contains { ($0 as? NSTextField)?.stringValue.contains("debug-0.log") == true })
                        func captureReview(_ suffix: String) throws {
                            RunLoop.main.run(until: Date().addingTimeInterval(0.18))
                            precondition(!NSApp.isActive && !child.isKeyWindow && !child.isMainWindow)
                            sequence += 1
                            let detail: [String: Any] = ["sequence": sequence, "name": name + suffix, "window": child.windowNumber]
                            try JSONSerialization.data(withJSONObject: detail).write(to: output.appendingPathComponent("state.json"), options: .atomic)
                            let ack = output.appendingPathComponent("ack-\(sequence)")
                            while !FileManager.default.fileExists(atPath: ack.path), Date() < timeout {
                                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                            }
                        }
                        try captureReview("-review")
                        func action(_ id: String) -> NSButton {
                            descendants(child.contentView!).first { $0.accessibilityIdentifier() == id } as! NSButton
                        }
                        let check = action("cleanup-item")
                        precondition(check.state == .off && !action("confirm-cleanup").isEnabled)
                        check.state = .on
                        precondition(check.sendAction(check.action, to: check.target))
                        try captureReview("-selected")
                        let review = action("confirm-cleanup")
                        precondition(review.isEnabled && review.sendAction(review.action, to: review.target))
                        precondition(action("confirm-cleanup") !== review)
                        try captureReview("-confirm")
                        window.cancelOperation(nil)
                        precondition(!child.isVisible && window.isVisible)
                    }
                }
            }
            presentation.close()
            let anchor = NSRect(x: origin.x + 745, y: origin.y + 700, width: 107, height: 24)
            let area = NSRect(x: origin.x + 535, y: origin.y + 80, width: 600, height: 700)
            for click in 1...500 {
                let stale = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 0, y: 0), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                    eventNumber: -click, clickCount: 1, pressure: 1)!
                let event = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: anchor.midX, y: anchor.midY), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
                    eventNumber: click, clickCount: 1, pressure: 1)!
                presentation.handleMouseDown(event, inAppWindow: false)
                if click % 4 == 0 { presentation.handleAppDeactivation(duringStatusClick: false) }
                presentation.toggle(anchor: anchor, visibleFrame: area, activate: false, event: event)
                presentation.toggle(anchor: anchor, visibleFrame: area, activate: false, event: event)
                presentation.handleMouseDown(stale, inAppWindow: false)
                precondition(presentation.isShown == (click % 2 == 1))
                precondition(!window.isKeyWindow && !window.isMainWindow)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            precondition(!presentation.isShown)
        }
        let measurements: [[String: Any]] = fields.compactMap { field in
            guard !field.stringValue.isEmpty, let cell = field.cell else { return nil }
            let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.bounds.width, height: 10000))
            return ["text": field.stringValue, "frame": NSStringFromRect(field.frame),
                    "natural": NSStringFromSize(cell.cellSize), "needed": NSStringFromSize(needed)]
        }
        let result: [String: Any] = ["states": states, "text_measurements": measurements, "fixture": true,
            "chrome_height": SettingsViewController.chromeHeight,
            "posted_input_events": false, "constructed_event_values": true, "arrowless_panel": true,
            "rapid_toggles": 1000, "duplicate_deliveries": 1000, "interleaved_deactivations": 250,
            "stale_mouse_events": 1000, "delayed_reopen": false]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: output.appendingPathComponent("result.json"))
    }

    @MainActor
    static func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
}
