//
//  SettingsBackupDiffWindow.swift
//  jj-type
//
//  The import confirmation: instead of "将覆盖 N 项设置，无法撤销", this shows
//  what actually changes (修改 / 新增 / 相同) so an import from an old machine
//  never silently rewrites a setting the user fixed yesterday. Secrets are only
//  ever counted, never printed.
//

import AppKit

final class SettingsBackupDiffWindowController: NSWindowController, NSWindowDelegate,
                                        NSTableViewDataSource, NSTableViewDelegate {

    private let diff: SettingsBackupDiff
    private let onConfirm: () -> Void
    private let onCancel: () -> Void

    private let table = NSTableView()
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")
    private let secretLabel = NSTextField(wrappingLabelWithString: "")
    private let showSameToggle = NSButton(checkboxWithTitle: "显示未变化的设置",
                                          target: nil, action: nil)
    /// The full row list; `visible` is what the table renders (see `applyFilter`).
    private var visible: [SettingsBackupDiffRow] = []

    private static let panelSize = NSSize(width: 720, height: 500)

    /// Presents the preview modally and calls exactly one of the two closures.
    static func present(backup: SettingsBackup,
                        diff: SettingsBackupDiff,
                        onConfirm: @escaping () -> Void,
                        onCancel: @escaping () -> Void) {
        let controller = SettingsBackupDiffWindowController(backup: backup, diff: diff,
                                                            onConfirm: onConfirm,
                                                            onCancel: onCancel)
        guard let window = controller.window else {
            onCancel()
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.runModal(for: window)
    }

    private init(backup: SettingsBackup, diff: SettingsBackupDiff,
                 onConfirm: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.diff = diff
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.panelSize),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "导入配置备份"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent(backup: backup)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - UI

    private func buildContent(backup: SettingsBackup) {
        guard let content = window?.contentView else { return }

        summaryLabel.font = Theme.body()
        summaryLabel.textColor = .labelColor
        let source = "来自 JJType \(backup.appVersion) · 导出时间 "
            + Self.stamp(backup.exportedAt) + "\n"
            + "\(diff.headline)，未在备份中的 \(diff.untouchedCount) 项当前设置会保留。"
        summaryLabel.stringValue = source
        summaryLabel.setAccessibilityLabel("备份差异摘要")

        var secretParts: [String] = []
        if diff.apiKeyCount > 0 { secretParts.append("\(diff.apiKeyCount) 个 API Key") }
        if diff.wifiPasswordCount > 0 { secretParts.append("\(diff.wifiPasswordCount) 个 Wi-Fi 密码") }
        if diff.portalPasswordCount > 0 { secretParts.append("\(diff.portalPasswordCount) 个网页认证密码") }
        if diff.authSecretCount > 0 { secretParts.append("\(diff.authSecretCount) 个接口认证密钥") }
        if diff.lostApiKeyCount > 0 {
            secretParts.append("本机 \(diff.lostApiKeyCount) 个服务商的 Key 将被清除（备份中没有它们）")
        }
        secretLabel.font = Theme.caption()
        secretLabel.textColor = secretParts.isEmpty ? .tertiaryLabelColor : .systemOrange
        secretLabel.stringValue = secretParts.isEmpty
            ? "本次备份不含任何密钥。"
            : "密钥：将写入 " + secretParts.joined(separator: "、") + "。导入后请妥善保管此文件。"

        showSameToggle.target = self
        showSameToggle.action = #selector(toggleSame)
        showSameToggle.font = Theme.caption()

        let columns: [(String, String, CGFloat, NSTextAlignment)] = [
            ("change", "状态", 62, .left),
            ("key", "设置项", 226, .left),
            ("current", "当前", 190, .left),
            ("incoming", "备份中", 190, .left),
        ]
        table.headerView = NSTableHeaderView()
        table.usesAutomaticRowHeights = false
        table.rowHeight = 30
        table.style = .inset
        table.backgroundColor = .clear
        table.gridStyleMask = [.solidHorizontalGridLineMask]
        table.gridColor = NSColor.separatorColor
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("导入差异列表")
        for (id, title, width, _) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 44
            table.addTableColumn(column)
        }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let importButton = Theme.primaryButton("导入并覆盖", symbol: "tray.and.arrow.down")
        importButton.target = self
        importButton.action = #selector(confirmClicked)
        importButton.keyEquivalent = "\r"
        let cancelButton = Theme.button("取消", symbol: "xmark")
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"
        let textStack = NSStackView(views: [summaryLabel, secretLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 4
        textStack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(textStack)
        content.addSubview(scroll)
        showSameToggle.translatesAutoresizingMaskIntoConstraints = false
        importButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(showSameToggle)
        content.addSubview(cancelButton)
        content.addSubview(importButton)
        applyFilter()

        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            textStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            textStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            scroll.leadingAnchor.constraint(equalTo: textStack.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: textStack.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: textStack.bottomAnchor, constant: 12),
            showSameToggle.leadingAnchor.constraint(equalTo: textStack.leadingAnchor),
            showSameToggle.centerYAnchor.constraint(equalTo: importButton.centerYAnchor),
            importButton.trailingAnchor.constraint(equalTo: textStack.trailingAnchor),
            cancelButton.trailingAnchor.constraint(equalTo: importButton.leadingAnchor, constant: -10),
            cancelButton.centerYAnchor.constraint(equalTo: importButton.centerYAnchor),
            importButton.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            importButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
    }

    private func applyFilter() {
        visible = showSameToggle.state == .on
            ? diff.rows
            : diff.rows.filter { $0.change != .same }
        table.reloadData()
    }

    @objc private func toggleSame() { applyFilter() }

    @objc private func confirmClicked() {
        NSApp.stopModal()
        window?.orderOut(nil)
        onConfirm()
    }

    @objc private func cancelClicked() {
        NSApp.stopModal()
        window?.orderOut(nil)
        onCancel()
    }

    /// Red close button must end the modal session too, otherwise the app sits in
    /// a modal loop with no visible window.
    func windowWillClose(_ notification: Notification) {
        if NSApp.modalWindow === window {
            NSApp.stopModal()
            onCancel()
        }
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?,
                   row: Int) -> Any? {
        guard row < visible.count, let id = tableColumn?.identifier.rawValue else { return nil }
        let item = visible[row]
        switch id {
        case "change": return item.change.rawValue
        case "key": return item.key.hasPrefix("jjtype.") ? String(item.key.dropFirst(7)) : item.key
        case "current": return item.current
        case "incoming": return item.incoming
        default: return nil
        }
    }

    func tableView(_ tableView: NSTableView, willDisplayCell cell: Any,
                   for tableRow: Int, tableColumn: NSTableColumn?) {
        guard let text = cell as? NSTextFieldCell, tableRow < visible.count else { return }
        let item = visible[tableRow]
        text.textColor = tableColumn?.identifier.rawValue == "change"
            ? SettingsBackupDiffWindowController.tint(for: item.change)
            : .labelColor
        text.font = tableColumn?.identifier.rawValue == "key" ? Theme.mono() : Theme.caption()
    }

    private static func tint(for change: SettingsBackupDiffRow.Change) -> NSColor {
        switch change {
        case .changed: return Theme.accent
        case .added: return .systemGreen
        case .same: return .tertiaryLabelColor
        }
    }
}
