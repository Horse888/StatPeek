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
            // Glass may otherwise resolve the attributed foreground in the
            // appearance of the window that created this button.
            let text = NSColor(name: nil) { appearance in
                let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return dark ? .white : .black
            }
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: symbol == "trash" ? NSColor.systemRed : text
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
    private var dashboardPlan: DiskCleanup.Plan?
    private var externalPlan: DiskCleanup.Plan?
    private var externalFailure: String?
    private(set) var scanningExternal = false
    private var externalSnapshot: DiskCleanup.Plan? {
        if scanningExternal || externalFailure != nil { return nil }
        return externalPlan ?? dashboardPlan
    }
    var plan: DiskCleanup.Plan? { external ? externalSnapshot : dashboardPlan }
    private var scanning = false
    private var quickRequest = false
    private var category: Category?
    private var categoryPage = 0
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
        self.dashboardPlan = plan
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

    func update(plan: DiskCleanup.Plan?, scanning: Bool = false, failure: String? = nil, quick: Bool = false) {
        quickRequest = quick
        if quick || plan?.source == .quick { external = false }
        dashboardPlan = plan
        externalPlan = nil
        externalFailure = nil
        scanningExternal = false
        self.scanning = scanning
        self.failure = failure
        reset()
    }

    // Keep two independent timestamps. Checking an external disk must not
    // extend the five-minute validity of a pre-existing internal selection.
    func updateExternal(plan: DiskCleanup.Plan?, scanning: Bool = false, failure: String? = nil) {
        external = true
        quickRequest = false
        self.scanning = scanning
        scanningExternal = scanning
        externalPlan = plan
        externalFailure = failure
        reset()
    }

    private func reset() {
        categories.removeAll()
        category = nil
        categoryPage = 0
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

    private struct Category {
        struct Key: Hashable {
            let kind: DiskCleanup.Kind
            let project: URL?
            let protected: Bool
        }
        let indices: IndexSet
        let bytes: Int64
        let title: String
        let symbol: String
        let impact: String
    }

    private var categories = [Category]()

    private func groups(_ plan: DiskCleanup.Plan) -> [Category] {
        let grouped = Dictionary(grouping: plan.items.indices) { index in
            let item = plan.items[index]
            return Category.Key(kind: item.kind, project: item.kind.project ? item.base : nil,
                                protected: item.needsException)
        }
        let result = grouped.values.map { indices -> Category in
            let first = plan.items[indices[0]]
            let symbol: String = switch first.kind {
            case .flutter: "hammer.fill"
            case .python, .ruff, .go: "chevron.left.forwardslash.chevron.right"
            case .simulator, .npm: "doc.text"
            default: "shippingbox"
            }
            let note = first.needsException ? "保护名单 · 需确认放行" :
                first.kind.needsReview ? "需复核 · 删除后无法恢复" : "可重建"
            return Category(indices: IndexSet(indices), bytes: indices.reduce(0) { $0 + plan.items[$1].bytes },
                            title: first.title, symbol: symbol, impact: note)
        }
        return result.sorted { $0.bytes == $1.bytes ? ($0.indices.first ?? 0) < ($1.indices.first ?? 0) : $0.bytes > $1.bytes }
    }

    // The row only navigates. It cannot select a group of files.
    private func addCategory(_ value: Category, index: Int, at y: CGFloat, in list: NSView) {
        let count = value.indices.intersection(selected).count
        let size = DiskFormatter.format(bytes: value.bytes) + "B"
        let subtitle = "\(value.indices.count) 项 · " + (count > 0 ? "已选 \(count) 项" : value.impact)
        let icon = NSImageView(frame: .init(x: 6, y: y + 15, width: 25, height: 25))
        icon.image = NSImage(systemSymbolName: value.symbol, accessibilityDescription: nil)
        icon.contentTintColor = count > 0 ? .systemGreen : .controlAccentColor
        list.addSubview(icon)
        label(value.title, .init(x: 42, y: y + 6, width: 230, height: 20), 13, .semibold, in: list)
        label(subtitle, .init(x: 42, y: y + 28, width: 244, height: 18), 11, .regular,
              count > 0 ? .systemGreen : .secondaryLabelColor, in: list)
        let amount = label(size, .init(x: 272, y: y + 17, width: 86, height: 20), 13, .medium, in: list)
        amount.alignment = .right
        let line = NSBox(frame: .init(x: 42, y: y + 53, width: 338, height: 1))
        line.boxType = .separator
        list.addSubview(line)
        let arrow = NSImageView(frame: .init(x: 365, y: y + 18, width: 14, height: 18))
        arrow.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        arrow.contentTintColor = .secondaryLabelColor
        list.addSubview(arrow)
        let open = NSButton(frame: .init(x: 0, y: y, width: 382, height: 53))
        open.title = ""
        open.isBordered = false
        open.tag = index
        open.target = self
        open.action = #selector(openCategory(_:))
        open.toolTip = value.indices.first.map { plan?.items[$0].path ?? value.title }
        open.setAccessibilityIdentifier("quick-category")
        open.setAccessibilityLabel([value.title, subtitle, size, "查看文件"].joined(separator: "，"))
        list.addSubview(open)
    }

    @objc private func openCategory(_ sender: NSButton) {
        guard !confirming, !scanning, sender.isDescendant(of: view), categories.indices.contains(sender.tag) else { return }
        category = categories[sender.tag]
        categoryPage = page
        page = 0
        render()
    }

    private struct Row {
        let group: String
        let title: String
        let path: String
        let amount: String
        let effect: String
        var index: Int?
        var categoryIndex: Int?
        var isMediaLibrary = false
    }

    private func rows(_ plan: DiskCleanup.Plan) -> [Row] {
        var rows = [Row]()
        categories = []
        let overview = plan.source == .quick && !external && !confirming && category == nil
        if overview {
            categories = groups(plan)
            for index in categories.indices {
                rows.append(Row(group: "按占用排序 · 点开查看文件", title: categories[index].title, path: "",
                                amount: "", effect: "", categoryIndex: index))
            }
        }
        let visible = plan.items.enumerated().filter {
            !overview && $0.element.volume.external == external &&
                (confirming ? selected.contains($0.offset) : category?.indices.contains($0.offset) ?? true)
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
        guard !confirming && category == nil else { return rows }
        var libraries = [Row]()
        for note in plan.notes where note.volume.external == external {
            let row = Row(group: note.group, title: note.title, path: note.path, amount: note.amount,
                          effect: note.reason, isMediaLibrary: note.isMediaLibrary)
            if external && note.isMediaLibrary { libraries.append(row) }
            else { rows.append(row) }
        }
        rows.insert(contentsOf: libraries, at: 0)
        if !external && plan.source != .mole {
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
        let failure = external ? externalFailure ?? self.failure : self.failure
        let headline = confirming ? (hasExceptions ? "确认本次放行" : "确认所选文件") : scanning ? (quickRequest ? "正在快速检查…" : scanningExternal ? "正在检查外接盘…" : "正在预扫描…") :
            failure != nil ? "扫描未完成" : external ? "外接盘清理" : plan?.source == .quick ? "快速清理" : plan?.mole == nil ? "清理范围" : "Mole 预扫描"
        label(headline, .init(x: 18, y: 466, width: 212, height: 26), 17, .semibold)
        if !confirming {
            button(scanning ? "停止扫描" : external ? "同时扫描两盘" : "Mole 深扫内置盘", scanning ? "stop.circle" : "sparkle.magnifyingglass",
                   "mole-preview", #selector(deepScan), 258, 462, 158)
        }
        let volumes = NSSegmentedControl(labels: ["内置盘", "外接盘"], trackingMode: .selectOne,
                                         target: self, action: #selector(changeVolume(_:)))
        volumes.frame = NSRect(x: 15, y: 420, width: 402, height: 32)
        volumes.selectedSegment = external ? 1 : 0
        volumes.setAccessibilityIdentifier("cleanup-volumes")
        volumes.isEnabled = !confirming && !scanning && dashboardPlan != nil
        for i in 0...1 {
            let snapshot = i == 1 ? externalSnapshot : dashboardPlan
            let items = snapshot?.items.filter { $0.volume.external == (i == 1) } ?? []
            let bytes = items.reduce(Int64.zero) { $0 + $1.bytes }
            let amount = bytes == 0 ? "0 B" : DiskFormatter.format(bytes: bytes) + "B"
            let suffix = snapshot == nil ? "" : i == 1 && snapshot?.includesExternal == false ? " · 未扫描" :
                snapshot?.expired == true ? " · 已过期" : snapshot?.partial == true && items.isEmpty ? " · 检查不完整" : " · 可选 " + amount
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
            if let index = row.categoryIndex {
                addCategory(categories[index], index: index, at: y, in: list)
                y += 54
                continue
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
            if row.isMediaLibrary {
                // Keep the first selectable cache visible even with all three mounts.
                let path = label(row.path, .init(x: 28, y: y, width: 354, height: 17),
                                 11, .regular, .dashboardSecondaryLabel, in: list)
                path.setAccessibilityIdentifier("protected-codex-path")
                path.setAccessibilityHelp(row.effect)
                path.isSelectable = true
                path.toolTip = row.path + "\n" + row.effect
                y += 22
                continue
            }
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
                externalPending ? "点「扫描外接盘」检查项目和 Gradle 缓存。\nCodex 仅显示占用，保留截图、录屏和设计稿。" :
                external ? "没有找到可核验的外接缓存。请检查磁盘连接和目录权限。只扫描已配置的位置，保留在用文件。" :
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
        let readOnly = !all.isEmpty && all.allSatisfy { $0.index == nil && $0.categoryIndex == nil }
        let hint = !categories.isEmpty && plan?.partial == false ? "点开分类可查看路径与影响。只清理手动勾选并再次确认的文件。" :
            hasExceptions && confirming ? "将永久删除勾选文件，仅本次放行，Mole 保护名单保持不变。" :
            hasExceptions ? (plan?.partial == true ? "仅展示部分结果。勾选并确认后仅本次放行，不修改保护名单。" :
                "独立缓存需 24 小时无变动且未占用。确认仅对本次有效。") :
            confirming ? "将永久删除上列已选文件。占用、变化或受保护的文件会跳过。" :
            scanning || failure != nil ? "尚未生成清单，不会执行清理。" :
            plan?.partial == true ? "仅展示已核验的部分结果。未查明的文件不会清理。" :
            readOnly ? "此盘仅有受保护或未通过核验的项目。目录与子项占用不累加。" :
            "切换磁盘会清空选择。占用中或已变化的文件会跳过。"
        label(hint, .init(x: 18, y: 56, width: 398, height: 20), 11, .regular, .secondaryLabelColor)
        let back = confirming || category != nil
        let scanTitle = external ? "扫描外接盘" : plan?.source == .quick ? "重新快扫" : "快扫内置盘"
        button(confirming ? "返回修改" : category != nil ? "全部分类" : scanTitle,
               back ? "chevron.backward" : external ? "externaldrive" : "arrow.clockwise",
               "rescan-cleanup", #selector(rescanFiles), 14, 14, 126).isEnabled = !scanning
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
            external && selected.isEmpty && plan?.items.contains(where: { $0.volume.external }) == false ?
                (plan?.partial == true ? "检查不完整 · 请重试" : "可选 0 项 · 资料保留") :
            selected.isEmpty && !categories.isEmpty ? "可选 \(plan?.items.count ?? 0) 项 · 尚未勾选" :
            selected.isEmpty && plan?.mole != nil && plan?.items.contains(where: { $0.volume.external == external }) == false
            ? "仅查看 · \(plan?.notes.filter { $0.volume.external == external }.count ?? 0) 项" :
            selected.isEmpty && plan?.partial == true && plan?.items.isEmpty == true ? "检查不完整 · 请重试" :
            selected.isEmpty && plan?.items.isEmpty == true ? (plan?.source == .panel ? "可快扫内置盘" : "快扫无候选 · 可深扫内置盘") :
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
        if confirming {
            confirming = false
            page = 0
            render()
        } else if category != nil {
            category = nil
            page = categoryPage
            render()
        } else { onRescan?() }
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
