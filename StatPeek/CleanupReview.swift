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
    let plan: DiskCleanup.Plan?
    var onRescan: (() -> Void)?
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?

    init(plan: DiskCleanup.Plan?) {
        self.plan = plan
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 344, height: 388))
        let title = NSTextField(labelWithString: "清理范围")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.frame = NSRect(x: 16, y: 343, width: 90, height: 26)
        view.addSubview(title)
        let summary = NSTextField(labelWithString: "")
        summary.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        summary.alignment = .right
        summary.frame = NSRect(x: 108, y: 345, width: 218, height: 21)
        summary.stringValue = plan.map {
            let prefix = $0.partial ? "部分可查 · " : ""
            return prefix + "\($0.items.count) 项 · 约 \($0.amount)"
        } ?? "无法检查"
        view.addSubview(summary)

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

        let hint = NSTextField(wrappingLabelWithString: plan == nil
            ? "无法读取保护名单，已暂停清理。请检查 ~/.config/mole/whitelist。"
            : "仅永久删除清单内闲置超过 30 天的文件。复核时跳过占用或变化的项目。实际释放空间可能不同。")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 16, y: 57, width: 312, height: 46)
        view.addSubview(hint)

        let rescan = NSButton.capsule("重新检查", symbol: "arrow.clockwise", frame: NSRect(x: 14, y: 14, width: 102, height: 30))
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
        confirm.action = #selector(confirmFiles)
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
        guard let plan else {
            add("未生成清理清单", heading: true)
            return result
        }
        if plan.limited { add("每次最多检查 512 个候选文件。本次仅处理以下项目。") }
        let grouped = Dictionary(grouping: plan.items, by: \.kind)
        for kind in DiskCleanup.Kind.allCases.sorted(by: { (grouped[$0]?.count ?? 0) > (grouped[$1]?.count ?? 0) }) {
            let items = grouped[kind] ?? []
            let state: String
            if plan.unavailable.contains(kind) { state = "无法检查，已跳过" }
            else if plan.protected.contains(kind) { state = "已保护" }
            else if items.isEmpty { state = plan.limited ? "本批无候选" : "无待清理项" }
            else { state = "\(items.count) 项 · " + DiskFormatter.format(bytes: items.reduce(0) { $0 + $1.bytes }) + "B" }
            add(kind.rawValue + "    " + state, heading: true)
            add("~/" + kind.directory)
            if !items.isEmpty {
                add(kind.effect)
                for item in items {
                    let file = item.relativePath.dropFirst(kind.directory.count + 1)
                    add("• \(file)   \(DiskFormatter.format(bytes: item.bytes))B")
                }
            }
            add("")
        }
        return result
    }

    @objc private func cancelReview() { onCancel?() }
    @objc private func rescanFiles() { onRescan?() }
    @objc private func confirmFiles() { onConfirm?() }
}
