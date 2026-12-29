import AppKit
import SwiftUI

@MainActor
final class SettingsViewController: NSViewController {
    static let headerHeight: CGFloat = 68
    static let footerHeight: CGFloat = 48
    static var chromeHeight: CGFloat { headerHeight + footerHeight }
    var cacheCare: CacheCareSchedule?
    var applicationIcon: NSImage?
    var scanDisk: @Sendable () throws -> DiskCleanup.Plan = { try DiskCleanup().scan() }
    var scanQuick: @Sendable () throws -> DiskCleanup.Plan = { try DiskCleanup().quickScan() }
    var scanExternal: @Sendable () throws -> DiskCleanup.Plan = { try DiskCleanup().externalScan() }
    var scanBothWithMole: @Sendable () throws -> DiskCleanup.Plan = { try DiskCleanup().deepScan(includeExternal: true) }
    var scanWithMole: @Sendable () throws -> DiskCleanup.Plan = { try DiskCleanup().deepScan() }
    var runCleanup: @MainActor @Sendable (DiskCleanup.Plan) async -> SpaceCleanup.Report = { plan in
        await Task.detached(priority: .utility) {
            SpaceCleanup.perform(sample: {
                plan.items.first.flatMap { DiskSpaceReader.read(at: Date(), volumeAt: $0.base) }
            }) { DiskCleanup().apply(plan) }
        }.value
    }
    private var inspection: Task<Void, Never>?
    private var plan: DiskCleanup.Plan?
    private var busy = false
    private var checked = false
    private var previewFailure: String?
    private let review = NSPopover()
    var runMemoryCleanup: @MainActor @Sendable () async -> SpaceCleanup.MemoryReport = {
        await Task.detached(priority: .userInitiated) { SpaceCleanup.performMemory() }.value
    }
    var onCleanupActivity: ((Bool) -> Void)?
    var onToggle: ((Metric) -> Void)?
    var onColor: ((Metric, MetricColor) -> Void)?
    var onLoginToggle: ((Bool) -> Void)?
    var onOpenLoginSettings: (() -> Void)?
    var onShowHistory: (() -> Void)?
    private let historyController = DiskHistoryViewController()
    private let scrollView = NSScrollView()
    private var dashboardContent: NSView!
    private var cards: [Metric: MetricCardView] = [:]
    private var moduleSymbols: [ModuleSymbolView] = []
    private var loginToggle: NSButton!
    private var loginStatus: LoginItemStatus = .notRegistered

    override func loadView() {
        let surface = GlassSurfaceView(frame: NSRect(x: 0, y: 0, width: 336, height: 700), cornerRadius: 24,
                                       interactive: false)
        view = surface
        dashboardContent = surface.content
        let icon = NSImageView(image: applicationIcon ?? NSImage(named: NSImage.applicationIconName)
                               ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
        icon.frame = NSRect(x: 15, y: 654, width: 34, height: 34)
        icon.imageScaling = .scaleProportionallyDown
        icon.autoresizingMask = .minYMargin
        icon.setAccessibilityElement(false)
        icon.setAccessibilityIdentifier("app-icon")
        dashboardContent.addSubview(icon)
        let heading = text("StatPeek", frame: NSRect(x: 56, y: 660, width: 142, height: 24), size: 18, weight: .semibold)
        let settings = NSButton.capsule("设置", symbol: "gearshape", frame: NSRect(x: 236, y: 652, width: 86, height: 32))
        settings.target = self
        settings.action = #selector(showSettings(_:))
        settings.autoresizingMask = .minYMargin
        settings.toolTip = "定时清理开发缓存和查看日志"
        settings.setAccessibilityIdentifier("dashboard-settings")
        dashboardContent.addSubview(settings)
        let subtitle = text("勾选显示在菜单栏 · 每 2 秒刷新", frame: NSRect(x: 56, y: 640, width: 178, height: 16), size: 11, color: .dashboardSecondaryLabel)
        heading.autoresizingMask = .minYMargin
        subtitle.autoresizingMask = .minYMargin
        scrollView.frame = NSRect(x: 0, y: Self.footerHeight, width: 336, height: 700 - Self.chromeHeight)
        // Its height is set explicitly below. Glass content can resize again after
        // window attachment; autoresizing the height would apply the delta twice.
        scrollView.autoresizingMask = .width
        scrollView.autohidesScrollers = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.contentView.wantsLayer = true
        scrollView.contentView.layer?.masksToBounds = true
        scrollView.setAccessibilityIdentifier("dashboard-scroll")
        let document = FlippedDashboardView(frame: NSRect(x: 0, y: 0, width: 336, height: 1010))
        scrollView.documentView = document
        dashboardContent.addSubview(scrollView)
        var y: CGFloat = 4
        for (index, metric) in Metric.allCases.enumerated() {
            let height: CGFloat = switch metric {
            case .disk: 134
            case .memory: 116
            default: 74
            }
            let card = MetricCardView(metric: metric, frame: NSRect(x: 14, y: y, width: 308, height: height))
            card.cleanupButton?.tag = index
            card.cleanupButton?.target = self
            card.cleanupButton?.action = #selector(cleanup(_:))
            card.detailsButton?.target = self
            card.detailsButton?.action = #selector(showReview(_:))
            card.toggle.tag = index
            card.toggle.target = self
            card.toggle.action = #selector(toggleMetric(_:))
            card.colorButton.target = self
            card.colorButton.action = #selector(colorChanged(_:))
            document.addSubview(card)
            cards[metric] = card
            moduleSymbols.append(card.symbol)
            y += height + 8
        }
        let historySymbol = ModuleSymbolView(name: "chart.xyaxis.line", color: .systemBlue,
                                             frame: NSRect(x: 17, y: y + 6, width: 18, height: 18))
        document.addSubview(historySymbol)
        moduleSymbols.append(historySymbol)
        text("磁盘记录", frame: NSRect(x: 39, y: y + 3, width: 235, height: 22), size: 15, weight: .semibold, in: document)
        y += 32
        let historyCard = DashboardCardView(frame: NSRect(x: 14, y: y, width: 308, height: 304))
        document.addSubview(historyCard)
        addChild(historyController)
        historyController.contentWidth = 308
        historyController.view.frame = NSRect(x: 0, y: 8, width: 308, height: 288)
        historyCard.contentView?.addSubview(historyController.view)
        y += 312
        document.setFrameSize(NSSize(width: 336, height: y + 4))
        loginToggle = NSButton(checkboxWithTitle: "开机自动启动", target: self, action: #selector(toggleLoginItem(_:)))
        loginToggle.font = .systemFont(ofSize: 10)
        loginToggle.frame = NSRect(x: 112, y: 11, width: 114, height: 26)
        loginToggle.allowsMixedState = true
        loginToggle.setAccessibilityIdentifier("launch-at-login")
        let loginMenu = NSMenu()
        let loginSettings = NSMenuItem(title: "系统登录项设置…", action: #selector(openLoginSettings), keyEquivalent: "")
        loginSettings.target = self
        loginMenu.addItem(loginSettings)
        loginToggle.menu = loginMenu
        dashboardContent.addSubview(loginToggle)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let versionLabel = text("v\(version) (\(build))", frame: NSRect(x: 16, y: 15, width: 88, height: 18), size: 11, color: .dashboardSecondaryLabel)
        versionLabel.setAccessibilityIdentifier("app-version")
        let quit = NSButton.capsule("退出", symbol: "power", frame: NSRect(x: 244, y: 10, width: 78, height: 28))
        quit.target = self
        quit.action = #selector(quitApp)
        quit.setAccessibilityIdentifier("quit-app")
        dashboardContent.addSubview(quit)
        NotificationCenter.default.addObserver(self, selector: #selector(updateSymbolMotion),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(updateSymbolMotion),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        fitToAvailableHeight(.greatestFiniteMagnitude)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateSymbolMotion()
    }

    override func viewWillDisappear() {
        stopSymbolMotion()
        super.viewWillDisappear()
    }

    func stopSymbolMotion() {
        moduleSymbols.forEach { $0.setAnimating(false) }
    }

    @objc private func updateSymbolMotion() {
        let allowed = view.window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for symbol in moduleSymbols {
            symbol.setAnimating(allowed && symbol.permitsAnimation && !symbol.visibleRect.isEmpty)
        }
    }

    func updateDiskHistory(store: DiskHistoryStore?, nextRecordingDate: Date?, error: String?) {
        historyController.store = store
        historyController.nextRecordingDate = nextRecordingDate
        historyController.recordingError = error
        if isViewLoaded, view.window?.isVisible == true { historyController.reload() }
    }

    func prepareToShow(availableHeight: CGFloat) {
        _ = view
        fitToAvailableHeight(availableHeight)
        onShowHistory?()
        historyController.reload()
    }

    func fitToAvailableHeight(_ availableHeight: CGFloat) {
        guard let document = scrollView.documentView else { return }
        let fixedHeight = Self.chromeHeight // Header and footer remain visible on short screens.
        let desiredHeight = document.frame.height + fixedHeight
        let height = min(desiredHeight, max(fixedHeight + 1, availableHeight))
        view.setFrameSize(NSSize(width: 336, height: height))
        scrollView.frame = NSRect(x: 0, y: Self.footerHeight, width: 336, height: height - fixedHeight)
        let needsScrolling = document.frame.height > scrollView.frame.height + 0.5
        scrollView.hasVerticalScroller = needsScrolling
        scrollView.verticalScrollElasticity = needsScrolling ? .allowed : .none
        if !needsScrolling { scrollView.contentView.scroll(to: .zero) }
    }

    func updateLoginItem(status: LoginItemStatus, error: String?) {
        _ = view
        loginStatus = status
        switch status {
        case .enabled: loginToggle.state = .on
        case .requiresApproval: loginToggle.state = .mixed
        case .notRegistered, .notFound: loginToggle.state = .off
        }
        let hint: String
        switch status {
        case .enabled: hint = "已启用 · 登录此账户时自动启动"
        case .notRegistered: hint = "登录此账户时自动启动"
        case .requiresApproval: hint = "等待批准 · 请在系统设置的登录项中允许 StatPeek"
        case .notFound: hint = "未找到系统启动项；勾选后重试注册"
        }
        loginToggle.toolTip = (error ?? hint) + " · 右键打开系统登录项设置"
        loginToggle.setAccessibilityHelp(error ?? hint)
        let color: NSColor = error != nil || status == .requiresApproval ? .systemOrange :
            (status == .enabled ? .labelColor : .secondaryLabelColor)
        loginToggle.attributedTitle = NSAttributedString(string: "开机自动启动", attributes: [.foregroundColor: color,
                                                                                             .font: NSFont.systemFont(ofSize: 11)])

    }

    func update(snapshot: MetricSnapshot, selection: MetricSelection) {
        _ = view
        for metric in Metric.allCases {
            let color = selection.color(for: metric)
            cards[metric]?.update(snapshot: snapshot, selected: selection.selected.contains(metric), color: color)
        }
        updateSymbolMotion()
    }


    func settingsMenu(enabled: Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector?, symbol: String? = nil) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            item.target = self
            item.isEnabled = action != nil
            return item
        }
        let daily = add("每天 04:30 清理开发缓存", #selector(toggleCacheCare), symbol: "calendar")
        daily.state = enabled ? .on : .off
        _ = add("仅在 StatPeek 运行时执行，错过后补做", nil)
        _ = add("查看上次清理日志…", #selector(showCacheLog), symbol: "doc.text")
        menu.addItem(.separator())
        _ = add("关注小红书 · ZY的App工坊 ↗", #selector(openProfile), symbol: "arrow.up.right.square")
        let footer = NSMenuItem()
        let signature = NSHostingView(rootView: ZYAppsFooter())
        signature.frame.size = NSSize(width: 268, height: signature.fittingSize.height)
        signature.setAccessibilityIdentifier("settings-signature")
        footer.view = signature
        menu.addItem(footer)
        return menu
    }

    @objc private func showSettings(_ sender: NSButton) {
        settingsMenu(enabled: cacheCare?.enabled == true).popUp(positioning: nil,
            at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY : 0), in: sender)
    }

    @objc private func toggleCacheCare() {
        guard let cacheCare else { return }
        let enable = !cacheCare.enabled
        if enable {
            let alert = NSAlert()
            alert.messageText = "每天 04:30 清理开发缓存？"
            alert.informativeText = "仅移除有已验签新版的真机旧安装缓存和超过 7 天的闲置 Instruments 临时跟踪。对已关机模拟器的重复壁纸和 Codex 重复截图做无损去重，保留原路径。需要 Xcode，访问受限的目录会跳过。首次开启立即执行。退出后暂停，错过的清理会在下次打开或唤醒时补做一次。"
            alert.addButton(withTitle: "开启")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        cacheCare.enabled = enable
    }

    @objc private func showCacheLog() {
        if !NSWorkspace.shared.open(CacheCare.log) {
            let alert = NSAlert()
            alert.messageText = "暂无可打开的清理日志"
            alert.informativeText = "首次定时清理结束后会生成日志。"
            alert.runModal()
        }
    }

    @objc private func openProfile() {
        guard let url = URL(string: "https://www.xiaohongshu.com/user/profile/67d0f7e7000000000e01f57b"),
              !NSWorkspace.shared.open(url) else { return }
        let alert = NSAlert()
        alert.messageText = "无法打开小红书"
        alert.informativeText = "可在小红书搜索「ZY的App工坊」。"
        alert.addButton(withTitle: "复制主页链接")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
    }

    func inspectDisk(force: Bool = false, showDetails: Bool = false) {
        guard !busy, inspection == nil, force || plan?.expired != false,
              let card = cards[.disk] else { return }
        plan = nil
        checked = false
        card.setResult("正在检查…")
        card.cleanupStatus.toolTip = nil
        card.setCleanupEnabled(false)
        card.detailsButton?.isEnabled = false
        inspection = Task { [weak self, scanDisk] in
            let scan = Task.detached(priority: .utility, operation: scanDisk)
            let result = await withTaskCancellationHandler {
                try? await scan.value
            } onCancel: { scan.cancel() }
            guard let self, !Task.isCancelled else { return }
            self.inspection = nil
            self.publish(result, card: card)
            if showDetails, self.view.window?.isVisible == true, let anchor = card.detailsButton {
                self.showReview(anchor)
            }
        }
    }

    private func publish(_ result: DiskCleanup.Plan?, card: MetricCardView, failure: String? = nil) {
        previewFailure = failure
        self.plan = result
        self.checked = true
        card.cleanupStatus.setAccessibilityHelp(nil)
        if let result {
            let local = result.internalItems
            let exceptions = local.filter(\.needsException).count
            if result.partial && local.isEmpty {
                card.cleanupStatus.stringValue = "内置盘检查不完整"
            } else if result.source == .panel && local.isEmpty {
                card.cleanupStatus.stringValue = "点击快扫内置盘"
            } else {
                let prefix = result.partial ? "内置盘部分" : "内置盘可选"
                card.cleanupStatus.stringValue = "\(prefix) · \(result.internalAmount)"
            }
            card.cleanupStatus.toolTip = "内置盘共 \(local.count) 项，其中 \(exceptions) 项需手动放行。外接盘单独计算。"
        } else {
            card.cleanupStatus.stringValue = "检查失败"
            card.cleanupStatus.toolTip = failure
        }
        self.updateActions()
    }

    private func startScan(_ content: CleanupReview, quick: Bool) {
        guard !busy, inspection == nil, review.isShown, review.contentViewController === content,
              let card = cards[.disk] else { return }
        let externalOnly = quick && content.external
        let operation = quick ? (externalOnly ? scanExternal : scanQuick) : (content.external ? scanBothWithMole : scanWithMole)
        if externalOnly {
            content.updateExternal(plan: nil, scanning: true)
        } else {
            content.update(plan: nil, scanning: true, quick: quick)
            card.setResult(quick ? "快扫内置盘…" : "Mole 扫描中…")
            card.cleanupStatus.toolTip = nil
        }
        inspection = Task { [weak self, weak content, operation] in
            let task = Task.detached(priority: .utility, operation: operation)
            let result = await withTaskCancellationHandler {
                await task.result
            } onCancel: { task.cancel() }
            guard !Task.isCancelled, let self, let content else { return }
            self.inspection = nil
            guard self.review.isShown, self.review.contentViewController === content else {
                self.publish(self.plan, card: card)
                return
            }
            if externalOnly {
                self.updateActions()
                switch result {
                case .success(let plan): content.updateExternal(plan: plan)
                case .failure:
                    content.updateExternal(plan: nil, failure: "无法核实外接盘或保护名单。请检查连接、目录权限和配置。")
                }
                return
            }
            switch result {
            case .success(let plan):
                self.publish(plan, card: card)
                content.update(plan: plan)
            case .failure(let error):
                let reason = (error as? MolePreview.Failure) ?? .incomplete
                let message = quick ? "无法核实扫描范围或保护名单。请检查目录权限与配置后重试。" : reason.message
                self.publish(nil, card: card, failure: message)
                content.update(plan: nil, failure: message, quick: quick)
            }
        }
        updateActions()
    }

    private func stopScan(_ content: CleanupReview) {
        guard review.contentViewController === content, let card = cards[.disk] else { return }
        inspection?.cancel()
        inspection = nil
        if content.scanningExternal {
            updateActions()
            content.updateExternal(plan: nil)
        } else {
            publish(plan, card: card, failure: previewFailure)
            content.update(plan: plan, failure: previewFailure)
        }
    }

    func dashboardClosed() {
        review.close()
        inspection?.cancel()
        inspection = nil
        review.contentViewController = nil
        stopSymbolMotion()
    }

    private func updateActions() {
        cards[.memory]?.setCleanupEnabled(!busy && inspection == nil)
        cards[.disk]?.setCleanupEnabled(!busy && inspection == nil && plan != nil)
        cards[.disk]?.detailsButton?.isEnabled = !busy && inspection == nil
    }

    @objc private func showReview(_ sender: NSButton) {
        guard !busy, inspection == nil, sender.isEnabled, let anchor = cards[.disk]?.detailsButton else { return }
        if review.isShown { review.close(); return }
        let quick = sender === cards[.disk]?.cleanupButton && (plan?.source != .quick || plan?.expired == true)
        if !quick && (!checked || plan?.expired == true) { inspectDisk(showDetails: true); return }
        let content = CleanupReview(plan: plan, failure: previewFailure)
        content.onDeepScan = { [weak self, weak content] in
            if let content { self?.startScan(content, quick: false) }
        }
        content.onStop = { [weak self, weak content] in
            if let content { self?.stopScan(content) }
        }
        content.onRescan = { [weak self, weak content] in
            if let content { self?.startScan(content, quick: true) }
        }
        content.onCancel = { [weak self] in self?.review.close() }
        content.onConfirm = { [weak self, weak content] plan in
            guard let self, self.inspection == nil, self.review.isShown, let content, self.review.contentViewController === content,
                  content.plan?.checked == plan.checked, !plan.items.isEmpty else { return }
            self.review.close()
            if plan.expired { self.inspectDisk(showDetails: true); return }
            self.beginCleanup(.disk, approved: plan)
        }
        review.behavior = .transient
        review.animates = false
        review.contentViewController = content
        review.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minX)
        if quick { startScan(content, quick: true) }
    }

    @objc private func cleanup(_ sender: NSButton) {
        guard sender.isEnabled else { return }
        if Metric.allCases[sender.tag] == .disk { showReview(sender) }
        else { beginCleanup(.memory) }
    }

    private func beginCleanup(_ metric: Metric, approved: DiskCleanup.Plan? = nil) {
        guard !busy, let card = cards[metric] else { return }
        busy = true
        updateActions()
        onCleanupActivity?(true)
        card.setResult("清理中…")
        card.cleanupStatus.toolTip = nil
        Task {
            if let approved {
                let result = await runCleanup(approved)
                plan = nil
                checked = false
                card.setResult(result.summary)
                card.cleanupStatus.toolTip = "按同卷可用空间的净变化计算。打开详情重新检查。"
            } else {
                let result = await runMemoryCleanup()
                card.setResult(result.summary)
                card.cleanupStatus.toolTip = "空闲内存按操作前后两次采样计算，耗时包含系统授权。"
            }
            card.cleanupStatus.setAccessibilityHelp(card.cleanupStatus.toolTip)
            busy = false
            updateActions()
            onCleanupActivity?(false)
        }
    }

    @objc private func colorChanged(_ sender: MetricColorButton) {
        guard let color = MetricColor(nsColor: sender.color) else { return }
        onColor?(sender.metric, color)
    }

    @discardableResult
    private func text(_ string: String, frame: NSRect, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor, in parent: NSView? = nil) -> NSTextField {
        let label = NSTextField(labelWithString: string)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.frame = frame
        (parent ?? dashboardContent).addSubview(label)
        return label
    }

    @objc private func toggleMetric(_ sender: NSButton) { onToggle?(Metric.allCases[sender.tag]) }
    @objc private func toggleLoginItem(_ sender: NSButton) { onLoginToggle?(loginStatus != .enabled && loginStatus != .requiresApproval) }
    @objc private func openLoginSettings() { onOpenLoginSettings?() }
    @objc private func quitApp() { NSApplication.shared.terminate(nil) }
}

@MainActor
private final class FlippedDashboardView: NSView { override var isFlipped: Bool { true } }

@MainActor
private class DashboardCardView: NSBox {
    var tint: NSColor = .systemGray { didSet { if tint != oldValue { updateColors() } } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        boxType = .custom
        titlePosition = .noTitle
        contentViewMargins = .zero
        cornerRadius = 18
        borderWidth = 0.5
        updateColors()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }
    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            borderColor = tint.withAlphaComponent(0.28)
            fillColor = tint.withAlphaComponent(0.095)
        }
    }
}

@MainActor
private final class MetricCardView: DashboardCardView {
    let metric: Metric
    let toggle: NSButton
    let colorButton: MetricColorButton
    let symbol: ModuleSymbolView
    private let value = NSTextField(labelWithString: "采样中…")
    private let progress = MetricProgressView()
    private let detail = NSTextField(labelWithString: "")
    private let percentage = NSTextField(labelWithString: "")
    private let titleLabel: NSTextField
    let cleanupStatus = NSTextField(labelWithString: "")
    private(set) var cleanupButton: NSButton?
    private(set) var detailsButton: NSButton?
    private var renderedColor: MetricColor?

    init(metric: Metric, frame: NSRect) {
        self.metric = metric
        toggle = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        titleLabel = NSTextField(labelWithString: metric.title)
        colorButton = MetricColorButton(metric: metric)
        let symbolName: String
        switch metric {
        case .disk: symbolName = "internaldrive.fill"
        case .cpu: symbolName = "cpu.fill"
        case .memory: symbolName = "memorychip.fill"
        case .gpu: symbolName = "cube.fill"
        }
        symbol = ModuleSymbolView(name: symbolName, color: .labelColor,
                                  frame: NSRect(x: 34, y: frame.height - 28, width: 18, height: 18), pointSize: 14)
        super.init(frame: frame)
        contentView?.addSubview(symbol)
        toggle.frame = NSRect(x: 8, y: frame.height - 32, width: 24, height: 26)
        toggle.setAccessibilityLabel(metric.title)
        toggle.font = .systemFont(ofSize: 12, weight: .medium)
        toggle.setAccessibilityIdentifier("toggle-\(metric.rawValue)")
        contentView?.addSubview(toggle)
        titleLabel.frame = NSRect(x: 56, y: frame.height - 28, width: metric == .disk ? 110 : 196, height: 18)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.setAccessibilityElement(false)
        contentView?.addSubview(titleLabel)
        value.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        value.alignment = .right
        value.frame = NSRect(x: 168, y: frame.height - 29, width: 96, height: 20)
        value.setAccessibilityIdentifier("reading-\(metric.rawValue)")
        if metric == .disk { contentView?.addSubview(value) }
        colorButton.frame = NSRect(x: 274, y: frame.height - 29, width: 20, height: 20)
        contentView?.addSubview(colorButton)
        progress.frame = NSRect(x: 14, y: frame.height - 42, width: 210, height: 6)
        progress.setAccessibilityIdentifier("progress-\(metric.rawValue)")
        contentView?.addSubview(progress)
        percentage.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        percentage.alignment = .right
        percentage.frame = NSRect(x: 230, y: frame.height - 47, width: 64, height: 17)
        percentage.setAccessibilityIdentifier(metric == .disk ? "usage-disk" : "reading-\(metric.rawValue)")
        contentView?.addSubview(percentage)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .dashboardSecondaryLabel
        detail.frame = NSRect(x: 14, y: frame.height - 66, width: 280, height: 17)
        detail.maximumNumberOfLines = 2
        detail.setAccessibilityIdentifier("detail-\(metric.rawValue)")
        contentView?.addSubview(detail)
        if metric == .disk || metric == .memory {
            let disk = metric == .disk
            let button = NSButton.capsule(disk ? "快速清理" : "一键清理", symbol: disk ? "sparkles" : "bolt.fill",
                                          frame: NSRect(x: 188, y: 10, width: 108, height: 32),
                                          tint: disk ? .systemBlue : .systemPurple)
            cleanupButton = button
            if disk {
                let info = NSButton.capsule("", symbol: "info.circle", frame: NSRect(x: 148, y: 11, width: 32, height: 30))
                info.toolTip = "查看清理范围与影响，或使用 Mole 深度扫描"
                info.setAccessibilityLabel(info.toolTip)
                info.setAccessibilityIdentifier("cleanup-details")
                contentView?.addSubview(info)
                detailsButton = info
                button.isEnabled = false
                let divider = NSBox(frame: NSRect(x: 14, y: 55, width: 280, height: 1))
                divider.boxType = .separator
                contentView?.addSubview(divider)
            }
            button.toolTip = disk ? "快速检查内置盘缓存，逐项勾选后再确认" : "授权回收文件缓存占用的内存"
            button.setAccessibilityLabel(metric == .disk ? "快速清理内置盘" : "一键清理内存")
            button.setAccessibilityHelp(button.toolTip)
            button.setAccessibilityIdentifier(metric == .disk ? "space-cleanup" : "memory-cleanup")
            cleanupStatus.stringValue = disk ? "尚未检查" : "回收文件缓存占用的内存"
            contentView?.addSubview(button)
            cleanupStatus.font = .monospacedDigitSystemFont(ofSize: disk ? 12 : 11, weight: disk ? .medium : .regular)
            cleanupStatus.textColor = disk ? .labelColor : .dashboardSecondaryLabel
            cleanupStatus.frame = NSRect(x: 14, y: 17, width: disk ? 132 : 172, height: 18)
            cleanupStatus.maximumNumberOfLines = 2
            cleanupStatus.setAccessibilityIdentifier(metric == .disk ? "cleanup-status" : "memory-cleanup-status")
            contentView?.addSubview(cleanupStatus)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setResult(_ text: String) {
        let multiline = text.contains("\n")
        cleanupStatus.font = .monospacedDigitSystemFont(ofSize: multiline ? 10 : (metric == .disk ? 12 : 11), weight: .medium)
        cleanupStatus.frame = NSRect(x: 14, y: multiline ? 8 : 17, width: metric == .disk ? 132 : 172, height: multiline ? 36 : 18)
        cleanupStatus.stringValue = text
    }

    func setCleanupEnabled(_ enabled: Bool) {
        cleanupButton?.isEnabled = enabled
        cleanupButton?.alphaValue = enabled ? 1 : 0.55
    }

    func update(snapshot: MetricSnapshot, selected: Bool, color: MetricColor) {
        toggle.state = selected ? .on : .off
        tint = selected ? color.nsColor : .systemGray
        symbol.contentTintColor = tint
        symbol.permitsAnimation = selected
        // Metric refreshes must not overwrite a color being chosen in the native picker.
        if renderedColor != color {
            renderedColor = color
            colorButton.color = color.nsColor
        }
        colorButton.alphaValue = selected ? 1 : 0.5
        titleLabel.textColor = selected ? .labelColor : .secondaryLabelColor
        value.stringValue = snapshot.readings[metric] ?? "采样中…"
        value.textColor = selected ? .labelColor : .secondaryLabelColor
        percentage.textColor = value.textColor
        progress.color = tint
        progress.percentage = snapshot.percentages[metric]
        percentage.stringValue = snapshot.percentages[metric].map { MetricMath.percentage($0) } ?? value.stringValue
        if metric == .disk, let disk = snapshot.disk {
            detail.stringValue = "已用 \(DiskFormatter.format(bytes: disk.usedBytes))  /  总容量 \(DiskFormatter.format(bytes: disk.totalBytes))"
        } else if metric == .disk { detail.stringValue = "暂时无法读取磁盘容量" }
        else if metric == .memory { detail.stringValue = "已使用内存 ÷ 物理内存" }
        else if metric == .gpu { detail.stringValue = value.stringValue == "不可用" ? "驱动未提供有效使用率" : "设备使用率 · 取决于驱动支持" }
        else { detail.stringValue = value.stringValue == "采样中…" ? "正在建立两次采样之间的基准" : "两次采样之间的处理器使用率" }
        detail.toolTip = detail.stringValue
    }
}

@MainActor
final class MetricColorButton: NSColorWell {
    let metric: Metric
    init(metric: Metric) {
        self.metric = metric
        super.init(frame: .zero)
        colorWellStyle = .minimal
        controlSize = .small
        isContinuous = true
        if #available(macOS 14.0, *) { supportsAlpha = false }
        toolTip = "选择\(metric.title)颜色"
        setAccessibilityLabel(toolTip)
        setAccessibilityIdentifier("color-\(metric.rawValue)")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
final class MetricProgressView: NSView {
    private var hosting: NSHostingView<NativeMetricProgress>!
    var color: NSColor = .labelColor { didSet { if color != oldValue { updateProgress() } } }
    var percentage: Double? {
        didSet {
            guard percentage != oldValue else { return }
            setAccessibilityValue(validPercentage.map { MetricMath.percentage($0) } ?? "不可用")
            updateProgress()
        }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        hosting = NSHostingView(rootView: NativeMetricProgress(percentage: nil, color: color))
        hosting.frame = bounds
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func updateProgress() {
        hosting?.rootView = NativeMetricProgress(percentage: validPercentage, color: color)
    }
    var validPercentage: Double? {
        guard let percentage, percentage.isFinite, (0...100).contains(percentage) else { return nil }
        return percentage
    }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .progressIndicator }
}

private struct NativeMetricProgress: View {
    let percentage: Double?
    let color: NSColor
    var body: some View {
        if let percentage {
            ProgressView(value: percentage, total: 100)
                .progressViewStyle(.linear)
                .tint(Color(nsColor: color))
        }
    }
}
