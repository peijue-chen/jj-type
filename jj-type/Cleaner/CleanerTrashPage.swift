//
//  CleanerTrashPage.swift
//  jj-type
//
//  废纸篓: shows size and item count in a hero card plus the item list, then
//  empties. ~/.Trash is TCC-protected (listing needs Full Disk Access), so
//  there are two paths: direct removal when the folder is readable, otherwise
//  the Finder AppleScript fallback (Automation grant — a -1743 opens the
//  automation guide).
//

import AppKit

final class CleanerTrashPage: CleanerBasePage {

    private var items: [CleanItem] = []
    private var permissionDenied = false
    private var didBuild = false

    private let heroCard = Theme.card()
    private let sizeLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let emptyButton = Theme.primaryButton("清空废纸篓", symbol: "trash.slash")
    private let finderButton = Theme.button("用 Finder 清空", symbol: "folder")
    private let fileCard = CleanerFileCard()

    override func pageDidAppear() {
        if !didBuild {
            didBuild = true
            buildPage()
            startScan()
        }
    }
    override func startScanAgain() {
        if !didBuild { buildPage() }
        startScan()
    }


    // MARK: - Layout

    private func buildPage() {
        addHeader("废纸篓", "清空后无法恢复。删除操作需要确认，"
                  + "若缺少「完全磁盘访问权限」可改用 Finder 清空。")

        sizeLabel.font = .systemFont(ofSize: 30, weight: .bold)
        sizeLabel.stringValue = "—"
        countLabel.font = Theme.body()
        countLabel.textColor = .secondaryLabelColor
        countLabel.stringValue = "正在读取…"

        emptyButton.target = self
        emptyButton.action = #selector(emptyDirectly)
        emptyButton.isEnabled = false
        finderButton.target = self
        finderButton.action = #selector(emptyViaFinder)

        let buttons = NSStackView(views: [emptyButton, finderButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let tile = IconTileView(symbol: "trash.fill", side: 34,
                                colors: [Theme.accent, Theme.accentDeep])
        let textStack = NSStackView(views: [sizeLabel, countLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 0

        let heroRow = NSStackView(views: [tile, textStack])
        heroRow.orientation = .horizontal
        heroRow.alignment = .centerY
        heroRow.spacing = 14

        heroCard.content.addArrangedSubview(heroRow)
        heroCard.content.addArrangedSubview(buttons)
        addBodyView(heroCard)

        fileCard.onInspectItem = { [weak self] item in
            self?.inspect(item: item)
        }
        addBodyView(fileCard)
        pinWidth(fileCard, height: 230)
    }

    // MARK: - Scan

    @objc func startScan() {
        runScan(title: "正在读取废纸篓…") { progress in
            .trash(CleanerScanner.scanTrash(progress: progress))
        } complete: { [weak self] output in
            guard let self, case let .trash(result) = output else { return }
            self.items = result.items
            self.permissionDenied = result.permissionDenied
            self.rebuild()
        }
    }

    private func rebuild() {
        resetInspect()
        let bytes = items.reduce(Int64(0)) { $0 + $1.byteSize }
        sizeLabel.stringValue = permissionDenied ? "无法读取" : CleanerFormat.size(bytes)
        countLabel.stringValue = permissionDenied
            ? "缺少完全磁盘访问权限"
            : (items.isEmpty ? "废纸篓是空的" : "\(items.count) 个项目")
        emptyButton.isEnabled = !items.isEmpty
        fileCard.reload(items,
                        selected: [],
                        emptyMessage: permissionDenied
                            ? "需要「完全磁盘访问权限」才能列出废纸篓内容，"
                              + "或直接使用「用 Finder 清空」。"
                            : "废纸篓是空的")

        // `setBody` replaces every arranged view, the header included — it has
        // to be rebuilt with the cards or it disappears after the first scan.
        let header = makeCleanerHeader(title: "废纸篓",
                                       subtitle: "清空后无法恢复。删除操作需要确认，"
                                        + "若缺少「完全磁盘访问权限」可改用 Finder 清空。")

        if permissionDenied {
            setBody([header, heroCard,
                     makeCleanerWarningCard(
                        CleanWarning(title: "需要完全磁盘访问权限",
                                     message: "JJType 无法读取废纸篓内容。授权后可显示体积与项目数。",
                                     needsFullDiskAccess: true)) {
                         CleanerPermissions.openFullDiskAccessSettings()
                     }])
            setFooter(mode: .idle, label: "无法读取废纸篓内容", primaryTitle: "用 Finder 清空",
                      action: { [weak self] in self?.emptyViaFinder() })
        } else {
            setBody([header, heroCard, fileCard])
            setFooter(mode: .idle,
                      label: items.isEmpty ? "废纸篓是空的" : "共 \(items.count) 项 · \(CleanerFormat.size(bytes))",
                      primaryTitle: items.isEmpty ? "重新扫描" : "清空废纸篓",
                      primaryEnabled: true,
                      action: items.isEmpty
                        ? { [weak self] in self?.startScan() }
                        : { [weak self] in self?.emptyDirectly() })
        }
    }

    // MARK: - Actions

    @objc private func emptyDirectly() {
        guard !items.isEmpty else { return }
        let total = items.reduce(Int64(0)) { $0 + $1.byteSize }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "清空废纸篓？"
        alert.informativeText = "将永久删除 \(items.count) 个项目（\(CleanerFormat.size(total))），"
            + "此操作无法撤销。"
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        alert.buttons.first?.keyEquivalent = ""
        alert.buttons.last?.keyEquivalent = "\r"
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let snapshot = items
        runDelete(title: "正在清空废纸篓…") { progress in
            CleanerService.emptyTrashDirectly(items: snapshot, progress: progress) ?? CleanResult()
        } complete: { [weak self] result in
            guard let self else { return }
            if result.failures.isEmpty {
                self.toast("已清空废纸篓")
                self.items = []
                self.rebuild()
            } else {
                self.toast("\(result.failures.count) 项未能删除",
                           symbol: "exclamationmark.triangle.fill")
                self.startScan()
            }
        }
    }

    @objc private func emptyViaFinder() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "用 Finder 清空废纸篓？"
        alert.informativeText = "Finder 会永久删除废纸篓中的所有项目，此操作无法撤销。"
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        alert.buttons.first?.keyEquivalent = ""
        alert.buttons.last?.keyEquivalent = "\r"
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        switch CleanerService.emptyTrashViaFinder() {
        case .success:
            items = []
            permissionDenied = false
            rebuild()
            toast("已通过 Finder 清空废纸篓")
        case .notPermitted:
            AutomationGuideWindowController.shared.showIfNeeded(force: true)
        case .failed(let reason):
            let failure = NSAlert()
            failure.messageText = "清空失败"
            failure.informativeText = reason
            failure.runModal()
        }
    }
}
