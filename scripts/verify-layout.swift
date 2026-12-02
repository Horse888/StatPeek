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
        controller.runCleanup = {
            SpaceCleanup.Report(delta: 125_000_000, seconds: 4.2, files: .init(), thumbnails: .completed, memory: .completed)
        }
        controller.runMemoryCleanup = {
            SpaceCleanup.MemoryReport(outcome: .completed, delta: 350_000_000, seconds: 2.1)
        }
        let button = descendants(controller.view).compactMap { $0 as? NSButton }
            .first { $0.accessibilityIdentifier() == "space-cleanup" }!
        precondition(button.sendAction(button.action, to: button.target))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            precondition(button.isEnabled)
            let memory = descendants(controller.view).compactMap { $0 as? NSButton }
                .first { $0.accessibilityIdentifier() == "memory-cleanup" }!
            precondition(memory.sendAction(memory.action, to: memory.target))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                precondition(memory.isEnabled)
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
        let fields = descendants(controller.view).compactMap { $0 as? NSTextField }
        fields.first { $0.accessibilityIdentifier() == "app-version" }?.stringValue = ProcessInfo.processInfo.environment["STATPEEK_FIXTURE_VERSION"] ?? "测试夹具"
        let scroll = descendants(controller.view).compactMap { $0 as? NSScrollView }.first!
        let document = scroll.documentView!
        let historyRange = descendants(controller.view).compactMap { $0 as? NSSegmentedControl }
            .first { $0.accessibilityIdentifier() == "history-range" }!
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
                let area = NSRect(x: 30, y: 80, width: 320, height: controller.view.frame.height + 12)
                let anchor = NSRect(x: 100, y: area.maxY, width: 107, height: 24)
                presentation.toggle(anchor: anchor, visibleFrame: area, activate: false)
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
                }
            }
            presentation.close()
            let anchor = NSRect(x: 100, y: 700, width: 107, height: 24)
            let area = NSRect(x: 30, y: 80, width: 1440, height: 700)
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
