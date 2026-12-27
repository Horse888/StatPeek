import AppKit

@MainActor
extension NSButton {
    static func capsule(_ title: String, symbol: String, frame: NSRect, tint: NSColor? = nil) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        let iconColor = (symbol == "power" ? NSColor.systemRed : tint) ?? NSColor.labelColor
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [iconColor]))
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.imageHugsTitle = true
        button.imageScaling = .scaleProportionallyDown
        button.controlSize = .small
        button.font = .systemFont(ofSize: 12, weight: .medium)
        if #available(macOS 26, *) {
            button.bezelStyle = .glass
            button.borderShape = .capsule
        } else {
            button.bezelStyle = .rounded
        }
        if !title.isEmpty {
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: symbol == "trash" ? NSColor.systemRed : .labelColor
            ])
        }
        button.frame = frame
        return button
    }
}

/// The contents and confirmation action share the same immutable scan.
@MainActor
final class CleanupReview: NSViewController {
    private(set) var plan: DiskCleanup.Plan?
    private var scanning = false
    private var failure: String?
    var onDeepScan: (() -> Void)?
    var onStop: (() -> Void)?
    var onRescan: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?

    init(plan: DiskCleanup.Plan?, failure: String? = nil) {
        self.plan = plan
        self.failure = failure
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 344, height: 436))
        render()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if scanning { onStop?() }
    }

    func update(plan: DiskCleanup.Plan?, scanning: Bool = false, failure: String? = nil) {
        self.plan = plan
        self.scanning = scanning
        self.failure = failure
        view.subviews.forEach { $0.removeFromSuperview() }
        render()
    }

    private func render() {
        let title = NSTextField(labelWithString: "清理范围")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.frame = NSRect(x: 16, y: 391, width: 90, height: 26)
        view.addSubview(title)
        let summary = NSTextField(labelWithString: "")
        summary.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        summary.alignment = .right
        summary.frame = NSRect(x: 108, y: 393, width: 218, height: 21)
        summary.stringValue = plan.map {
            let prefix = $0.partial ? "部分可查 · " : ""
            return prefix + "\($0.items.count) 项 · 约 \($0.amount)"
        } ?? "无法检查"
        if scanning { summary.stringValue = "正在预扫描…" }
        if failure != nil { summary.stringValue = "深度扫描未完成" }
        view.addSubview(summary)

        let deep = NSButton.capsule(scanning ? "停止扫描" : "Mole 深度扫描",
            symbol: scanning ? "stop.circle" : "sparkle.magnifyingglass",
            frame: NSRect(x: 14, y: 350, width: 152, height: 30), tint: .systemBlue)
        deep.target = self
        deep.action = #selector(deepScan)
        deep.setAccessibilityIdentifier("mole-preview")
        deep.toolTip = "按需运行 Mole 只读检查，不会请求管理员权限。"
        view.addSubview(deep)
        let mode = NSTextField(labelWithString: scanning ? "关闭详情即可停止" :
            (failure != nil ? "可重试" : plan == nil ? "检查失败" : plan?.mole == nil ? "快速检查" : "已完成深度扫描"))
        mode.textColor = .secondaryLabelColor
        mode.font = .systemFont(ofSize: 12)
        mode.alignment = .right
        mode.frame = NSRect(x: 172, y: 355, width: 154, height: 20)
        view.addSubview(mode)
        let divider = NSBox(frame: NSRect(x: 16, y: 339, width: 312, height: 1))
        divider.boxType = .separator
        view.addSubview(divider)

        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 12, y: 113, width: 320, height: 221)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        let list = scroll.documentView as! NSTextView
        list.drawsBackground = false
        list.isEditable = false
        list.isSelectable = true
        list.setAccessibilityIdentifier("disk-impact-list")
        list.textStorage?.setAttributedString(contents())
        view.addSubview(scroll)

        let hint = NSTextField(wrappingLabelWithString: scanning || failure != nil
            ? "本次尚未生成可清理清单，不会删除文件。"
            : plan == nil
            ? "无法读取保护名单，已暂停清理。请检查 ~/.config/mole/whitelist。"
            : plan?.items.isEmpty == true
            ? "本次没有可删除的文件。目录占用仅供参考，不会清空整个目录。"
            : "确认后永久删除清单内闲置超过 30 天的文件。占用或变化的文件会跳过，目录占用不计入清理。")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 16, y: 57, width: 312, height: 46)
        view.addSubview(hint)

        let rescan = NSButton.capsule("快速检查", symbol: "arrow.clockwise", frame: NSRect(x: 14, y: 14, width: 102, height: 30))
        rescan.isEnabled = !scanning
        rescan.target = self
        rescan.action = #selector(rescanFiles)
        rescan.setAccessibilityIdentifier("rescan-cleanup")
        view.addSubview(rescan)
        let cancel = NSButton.capsule("取消", symbol: "xmark", frame: NSRect(x: 128, y: 14, width: 80, height: 30))
        cancel.target = self
        cancel.action = #selector(cancelReview)
        view.addSubview(cancel)
        let confirm = NSButton.capsule("确认清理", symbol: "trash", frame: NSRect(x: 216, y: 14, width: 114, height: 30), tint: .systemRed)
        confirm.target = self
        confirm.action = #selector(confirmFiles(_:))
        confirm.setAccessibilityIdentifier("confirm-cleanup")
        confirm.isEnabled = plan?.items.isEmpty == false && plan?.expired == false
        view.addSubview(confirm)
    }

    private func contents() -> NSAttributedString {
        let result = NSMutableAttributedString()
        func add(_ text: String, heading: Bool = false) {
            result.append(NSAttributedString(string: text + "\n", attributes: [
                .font: NSFont.systemFont(ofSize: heading ? 13 : 11, weight: heading ? .semibold : .regular),
                .foregroundColor: heading ? NSColor.labelColor : NSColor.dashboardSecondaryLabel
            ]))
        }
        if scanning {
            add("正在检查本机缓存", heading: true)
            add("Mole 只读预扫描可能需要一两分钟。完成后会逐项核对文件身份、保护名单与占用情况。")
            return result
        }
        if let failure {
            add("深度扫描未完成", heading: true)
            add(failure)
            return result
        }
        guard let plan else {
            add("未生成清理清单", heading: true)
            return result
        }
        if plan.items.isEmpty {
            add(plan.partial ? "部分位置无法检查" : "暂无可安全清理的文件", heading: true)
            add("已排除保护名单内、使用中或近 30 天有活动的文件。\n")
        } else {
            add("可清理文件", heading: true)
        }
        if plan.limited { add("每次最多检查 512 个候选文件。本次仅处理以下项目。") }
        let grouped = Dictionary(grouping: plan.items, by: \.kind)
        for kind in DiskCleanup.Kind.allCases where grouped[kind] != nil {
            let items = grouped[kind] ?? []
            let amount = DiskFormatter.format(bytes: items.reduce(0) { $0 + $1.bytes }) + "B"
            add(kind.rawValue + "    \(items.count) 项 · \(amount)", heading: true)
            add("~/" + kind.directory)
            add(kind.effect)
            for item in items {
                let file = item.relativePath.dropFirst(kind.directory.count + 1)
                add("• \(file)   \(DiskFormatter.format(bytes: item.bytes))B")
            }
            add("")
        }
        if let mole = plan.mole {
            let added = plan.items.filter { $0.kind.requiresMole }.count
            add("Mole 预扫描 · 额外可清理 \(added) 项", heading: true)
            add("仅检查用户文件。受隔离限制，无法确认应用是否空闲时会保留其缓存。")
            if !mole.hints.isEmpty {
                add("\n目录占用 · 不计入清理", heading: true)
                for hint in mole.hints { add(hint) }
            }
            let included = Set(plan.items.map(\.relativePath))
            let other = mole.entries.filter { !included.contains($0.relative) }
            if !other.isEmpty {
                add("\n其他路径 · 不整项清理", heading: true)
                for entry in other.prefix(80) {
                    let size = entry.estimate.map { $0 == 0 ? "  0 B" : "  约 " + DiskFormatter.format(bytes: $0) + "B" } ?? ""
                    add("• ~/" + entry.relative + size)
                }
                if other.count > 80 { add("另有 \(other.count - 80) 条参考路径未展示。") }
            }
            add("")
        }
        let skipped = DiskCleanup.Kind.allCases.filter {
            grouped[$0] == nil && (!$0.requiresMole || plan.unavailable.contains($0) || plan.protected.contains($0))
        }
        if !skipped.isEmpty { add("未纳入清理", heading: true) }
        for kind in skipped {
            let state = plan.unavailable.contains(kind) ? "无法检查" : plan.protected.contains(kind) ? "已保护" :
                plan.limited ? "本批无候选" : "无待清理项"
            add(kind.rawValue + "  ·  " + state)
            add("~/" + kind.directory + "\n")
        }
        return result
    }

    @objc private func deepScan() {
        if scanning { onStop?() } else { onDeepScan?() }
    }

    @objc private func cancelReview() { onCancel?() }
    @objc private func rescanFiles() { onRescan?() }
    @objc private func confirmFiles(_ sender: NSButton) {
        guard sender.superview === view, sender.isEnabled, !scanning else { return }
        onConfirm?()
    }
}
