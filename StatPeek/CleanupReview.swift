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

private final class ReviewSurface: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.withAlphaComponent(0.86).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill()
    }
}

private final class ReviewList: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class CleanupReview: NSViewController {
    private(set) var plan: DiskCleanup.Plan?
    private var scanning = false
    private var failure: String?
    private(set) var external = false
    private var externalPending: Bool { external && plan?.includesExternal == false }
    private var selected = IndexSet()
    private var confirming = false
    private var page = 0
    private let pageSize = 24
    private var summary = NSTextField()
    private var confirm = NSButton()
    var onDeepScan: (() -> Void)?
    var onStop: (() -> Void)?
    var onRescan: (() -> Void)?
    var onConfirm: ((DiskCleanup.Plan) -> Void)?
    var onCancel: (() -> Void)?
    var reviewedSelection: DiskCleanup.Plan? { confirming ? plan?.selecting(selected) : nil }

    init(plan: DiskCleanup.Plan?, failure: String? = nil) {
        self.plan = plan
        self.failure = failure
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = ReviewSurface(frame: NSRect(x: 0, y: 0, width: 432, height: 510))
        render()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if scanning { onStop?() }
        selected.removeAll()
        confirming = false
    }

    func update(plan: DiskCleanup.Plan?, scanning: Bool = false, failure: String? = nil) {
        self.plan = plan
        self.scanning = scanning
        self.failure = failure
        reset()
    }

    private func reset() {
        selected.removeAll()
        confirming = false
        page = 0
        if isViewLoaded { render() }
    }

    @discardableResult
    private func label(_ text: String, _ frame: NSRect, _ size: CGFloat = 12,
                       _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor,
                       in parent: NSView? = nil) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byTruncatingMiddle
        field.frame = frame
        (parent ?? view).addSubview(field)
        return field
    }

    @discardableResult
    private func button(_ title: String, _ symbol: String, _ id: String, _ action: Selector,
                        _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, tint: NSColor = .systemBlue) -> NSButton {
        let b = NSButton.capsule(title, symbol: symbol, frame: NSRect(x: x, y: y, width: width, height: 30), tint: tint)
        b.target = self
        b.action = action
        b.setAccessibilityIdentifier(id)
        view.addSubview(b)
        return b
    }

    private struct Row {
        let group: String
        let title: String
        let path: String
        let amount: String
        let effect: String
        var index: Int?
    }

    private func rows(_ plan: DiskCleanup.Plan) -> [Row] {
        var rows = [Row]()
        let visible = plan.items.enumerated().filter {
            $0.element.volume.external == external && (!confirming || selected.contains($0.offset))
        }
        let exceptions = visible.filter(\.element.needsException)
        let total = exceptions.reduce(Int64.zero) { $0 + $1.element.bytes }
        let heading = "保护名单内 · 可重建  \(exceptions.count) 项 · \(DiskFormatter.format(bytes: total))B"
        for (index, item) in exceptions {
            rows.append(Row(group: heading, title: item.title, path: item.path,
                            amount: DiskFormatter.format(bytes: item.bytes) + "B",
                            effect: item.effect, index: index))
        }
        for review in [false, true] {
            for (index, item) in visible where !item.needsException && item.kind.needsReview == review {
                rows.append(Row(group: review ? "需复核" : "可重建", title: item.title,
                                path: item.path, amount: DiskFormatter.format(bytes: item.bytes) + "B",
                                effect: item.effect, index: index))
            }
        }
        guard !confirming else { return rows }
        for note in plan.notes where note.volume.external == external {
            rows.append(Row(group: note.group, title: note.title, path: note.path,
                            amount: note.amount, effect: note.reason))
        }
        if !external && plan.mole == nil {
            for kind in DiskCleanup.Kind.allCases where !kind.project &&
                (plan.unavailable.contains(kind) || plan.protected.contains(kind)) {
                rows.append(Row(group: "未纳入", title: kind.rawValue, path: "~/" + kind.directory,
                                amount: plan.unavailable.contains(kind) ? "无法检查" : "已保护",
                                effect: "未核定可清理大小。 " + kind.effect))
            }
        }
        return rows
    }

    private func render() {
        view.subviews.forEach { $0.removeFromSuperview() }
        let hasExceptions = plan?.items.enumerated().contains {
            $0.element.volume.external == external && $0.element.needsException && (!confirming || selected.contains($0.offset))
        } == true
        let headline = confirming ? (hasExceptions ? "确认本次放行" : "确认所选文件") : scanning ? "正在预扫描…" :
            failure != nil ? "深度扫描未完成" : plan?.mole == nil ? "清理范围" : "Mole 预扫描"
        label(headline, .init(x: 18, y: 466, width: 212, height: 26), 17, .semibold)
        if !confirming {
            button(scanning ? "停止扫描" : external ? "同时扫描两盘" : "深扫内置盘", scanning ? "stop.circle" : "sparkle.magnifyingglass",
                   "mole-preview", #selector(deepScan), 258, 462, 158)
        }
        let volumes = NSSegmentedControl(labels: ["内置盘", "外接盘"], trackingMode: .selectOne,
                                         target: self, action: #selector(changeVolume(_:)))
        volumes.frame = NSRect(x: 15, y: 420, width: 402, height: 32)
        volumes.selectedSegment = external ? 1 : 0
        volumes.setAccessibilityIdentifier("cleanup-volumes")
        volumes.isEnabled = !confirming && plan != nil
        for i in 0...1 {
            let items = plan?.items.filter { $0.volume.external == (i == 1) } ?? []
            let bytes = items.reduce(Int64.zero) { $0 + $1.bytes }
            let amount = bytes == 0 ? "0 B" : DiskFormatter.format(bytes: bytes) + "B"
            let suffix = plan == nil ? "" : i == 1 && plan?.includesExternal == false ? " · 未扫描" : " · 可选 " + amount
            volumes.setLabel((i == 0 ? "内置盘" : "外接盘") + suffix, forSegment: i)
            volumes.setImage(NSImage(systemSymbolName: i == 0 ? "internaldrive" : "externaldrive", accessibilityDescription: nil), forSegment: i)
            volumes.setWidth(194, forSegment: i)
        }
        view.addSubview(volumes)

        let all = plan.map(rows) ?? []
        let pages = max(1, (all.count + pageSize - 1) / pageSize)
        let scroll = NSScrollView(frame: .init(x: 14, y: 108, width: 404, height: 302))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        let list = ReviewList(frame: NSRect(x: 0, y: 0, width: 384, height: 302))
        list.setAccessibilityIdentifier("disk-impact-list")
        scroll.documentView = list
        view.addSubview(scroll)
        var y: CGFloat = 0
        var last = ""
        for row in all.dropFirst(page * pageSize).prefix(pageSize) {
            if last != row.group {
                last = row.group
                let color: NSColor = row.index == nil ? .secondaryLabelColor : last == "可重建" ? .systemGreen : .systemOrange
                label(last, .init(x: 4, y: y + 5, width: 370, height: 20), 12, .semibold, color, in: list)
                y += 30
            }
            if let index = row.index, !confirming {
                let toggle = NSButton(checkboxWithTitle: "", target: self, action: #selector(selectItem(_:)))
                toggle.frame = .init(x: 3, y: y, width: 22, height: 22)
                toggle.tag = index
                toggle.state = selected.contains(index) ? .on : .off
                toggle.isEnabled = plan?.expired == false
                toggle.setAccessibilityIdentifier("cleanup-item")
                if plan?.items[index].needsException == true {
                    toggle.setAccessibilityHelp("当前在 Mole 保护名单中，仅本次可放行。")
                }
                toggle.setAccessibilityLabel([row.title, row.amount, row.path, row.effect].joined(separator: "，"))
                list.addSubview(toggle)
            } else {
                let symbol = row.index == nil ? "lock.fill" : "checkmark.circle.fill"
                let icon = NSImageView(frame: .init(x: 4, y: y + 2, width: 18, height: 16))
                icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: row.index == nil ? "保留" : "已选")
                icon.contentTintColor = row.index == nil ? .tertiaryLabelColor : .controlAccentColor
                list.addSubview(icon)
            }
            label(row.title, .init(x: 28, y: y + 1, width: 244, height: 19), 13, .medium, in: list)
            let amount = label(row.amount, .init(x: 272, y: y + 1, width: 110, height: 19), 13, .medium, in: list)
            amount.alignment = .right
            if let index = row.index, let plan { amount.toolTip = "\(plan.items[index].bytes) 字节" }
            y += 22
            for (offset, text) in [row.path, row.effect].enumerated() {
                let field = NSTextField(wrappingLabelWithString: text)
                field.font = .systemFont(ofSize: offset == 0 ? 11 : 12)
                field.textColor = offset == 0 ? .dashboardSecondaryLabel : .labelColor
                field.isSelectable = true
                field.lineBreakMode = .byCharWrapping
                let height = ceil(field.cell!.cellSize(forBounds: .init(x: 0, y: 0, width: 354, height: 2000)).height) + 2
                field.frame = .init(x: 28, y: y, width: 354, height: height)
                field.toolTip = text
                list.addSubview(field)
                y += height + 1
            }
            let line = NSBox(frame: .init(x: 28, y: y + 6, width: 354, height: 1))
            line.boxType = .separator
            list.addSubview(line)
            y += 16
        }
        list.setFrameSize(.init(width: 384, height: max(302, y)))
        if all.isEmpty {
            let message = failure ?? (scanning ? "正在只读检查缓存与项目占用。关闭详情即可停止，不会删除文件。" :
                plan == nil ? "无法读取保护名单，已暂停清理。请检查 ~/.config/mole/whitelist。" :
                externalPending ? "默认只扫描内置盘。点右上角「同时扫描两盘」可检查外接盘，容量分开显示。" :
                "本轮没有此磁盘的候选文件。深度扫描仅检查已配置位置，近期变动、占用中或无法核实的文件会保留。")
            let field = NSTextField(wrappingLabelWithString: message)
            field.frame = .init(x: 22, y: 78, width: 340, height: 110)
            field.alignment = .center
            field.textColor = .secondaryLabelColor
            list.addSubview(field)
        }
        summary = label("", .init(x: 18, y: 80, width: 254, height: 20), 13, .medium)
        if pages > 1 {
            button("", "chevron.left", "previous-page", #selector(previous), 271, 76, 36).isEnabled = page > 0
            label("\(page + 1) / \(pages)", .init(x: 307, y: 80, width: 72, height: 20)).alignment = .center
            button("", "chevron.right", "next-page", #selector(nextPage), 379, 76, 36).isEnabled = page + 1 < pages
        }
        let readOnly = plan?.mole != nil && !all.isEmpty && all.allSatisfy { $0.index == nil }
        let hint = hasExceptions && confirming ? "将永久删除勾选文件，仅本次放行，Mole 保护名单保持不变。" :
            hasExceptions ? (plan?.partial == true ? "仅展示部分结果。勾选并确认后仅本次放行，不修改保护名单。" :
                "独立缓存需 24 小时无变动且未占用。确认仅对本次有效。") :
            confirming ? "将永久删除上列已选文件。占用、变化或受保护的文件会跳过。" :
            scanning || failure != nil ? "尚未生成清单，不会执行清理。" :
            plan?.partial == true ? "仅展示已核验的部分结果。未查明的文件不会清理。" :
            readOnly ? "此盘仅有受保护或未通过核验的项目。目录与子项占用不累加。" :
            "切换磁盘会清空选择。占用中或已变化的文件会跳过。"
        label(hint, .init(x: 18, y: 56, width: 398, height: 20), 11, .regular, .secondaryLabelColor)
        button(confirming ? "返回修改" : "快速检查", confirming ? "chevron.backward" : "arrow.clockwise",
               "rescan-cleanup", #selector(rescanFiles), 14, 14, 111).isEnabled = !scanning
        button("取消", "xmark", "cancel-review", #selector(cancelReview), 190, 14, 82)
        confirm = button(confirming ? (hasExceptions ? "放行并清理" : "确认清理") : "核对所选", confirming ? "trash" : "checklist",
                         "confirm-cleanup", #selector(confirmFiles(_:)), 280, 14, 136, tint: confirming ? .systemRed : .systemBlue)
        updateSelection()
    }

    private func updateSelection() {
        let approval = plan?.selecting(selected)
        confirm.isEnabled = approval != nil && !scanning
        summary.stringValue = plan?.expired == true ? "清单已过期，请重新检查" : plan == nil ? "" :
            externalPending ? "外接盘尚未扫描" :
            selected.isEmpty && plan?.mole != nil && plan?.items.contains(where: { $0.volume.external == external }) == false
            ? "仅查看 · \(plan?.notes.filter { $0.volume.external == external }.count ?? 0) 项" :
            selected.isEmpty && plan?.items.isEmpty == true ? "快查无候选 · 可深扫内置盘" :
            selected.isEmpty ? "尚未勾选 · 请选择要清理的文件" :
            "已选 \(selected.count) 项 · \(approval?.amount ?? "0 B")"
    }

    @objc private func changeVolume(_ sender: NSSegmentedControl) {
        guard sender.isEnabled, sender.superview === view else { return }
        external = sender.selectedSegment == 1
        reset()
    }

    @objc private func selectItem(_ sender: NSButton) {
        guard sender.isDescendant(of: view), sender.isEnabled, !confirming else { return }
        if sender.state == .on {
            var next = selected
            next.insert(sender.tag)
            guard plan?.selecting(next) != nil else {
                sender.state = .off
                summary.stringValue = plan?.expired == true ? "清单已过期，请重新检查" : "请先完成当前磁盘的清理"
                return
            }
            selected = next
        } else { selected.remove(sender.tag) }
        updateSelection()
    }

    @objc private func previous() { page = max(0, page - 1); render() }
    @objc private func nextPage() { page += 1; render() }
    @objc private func deepScan() { if scanning { onStop?() } else { onDeepScan?() } }
    @objc private func cancelReview() { onCancel?() }
    @objc private func rescanFiles() {
        if confirming { confirming = false; page = 0; render() } else { onRescan?() }
    }
    @objc private func confirmFiles(_ sender: NSButton) {
        guard sender === confirm, sender.isEnabled, !scanning else { return }
        guard plan?.selecting(selected) != nil else { reset(); return }
        if confirming {
            guard let approved = plan?.confirmedSelection(selected) else { reset(); return }
            sender.isEnabled = false
            onConfirm?(approved)
        } else { confirming = true; page = 0; render() }
    }
}
