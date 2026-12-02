//
//  CleanerSmartPage.swift
//  jj-type
//
//  智能清理: one scan, grouped result cards (caches / logs / Xcode / iOS
//  backups / Trash), tri-state group selection and a single 清理 action.
//  Safe groups start checked; iOS backups and the Trash do not.
//

import AppKit

final class CleanerSmartPage: CleanerBasePage {

    private var groups: [CleanGroup] = []
    private var cards: [CleanerGroupCard] = []
    private var warnings: [CleanWarning] = []
    private var hasScanned = false

    override func pageDidAppear() {
        guard !hasScanned else { return }
        startScan()
    }
    override func startScanAgain() {
        startScan()
    }


    // MARK: - Scan

    @objc func startScan() {
        runScan(title: "正在扫描可清理的项目…") { progress in
            .smart(CleanerScanner.scanSmart(progress: progress))
        } complete: { [weak self] output in
            guard let self, case let .smart(result) = output else { return }
            self.apply(result)
        }
    }

    private func apply(_ result: SmartScanResult) {
        hasScanned = true
        groups = result.groups
        warnings = result.warnings
        rebuildCards()
        updateFooter()
    }

    private func rebuildCards() {
        cards.removeAll()
        resetInspect()
        var views: [NSView] = [makeCleanerHeader(
            title: "智能清理",
            subtitle: "扫描缓存、日志、开发产物与备份。缓存和日志会被直接删除，"
                + "备份与废纸篓可随时还原。点击任意一行可以查看它的位置与用途。")]

        if groups.isEmpty {
            views.append(emptyCard(message: "没有发现可清理的项目，系统很干净。"))
        } else {
            for group in groups {
                let card = CleanerGroupCard(group: group, width: contentWidth)
                card.onSelectionChanged = { [weak self] _ in
                    // The card already mutated its own copy; sync the page's.
                    // Capture the ID, never the card: a strong `card` here
                    // would be retained by the card's own closure.
                    self?.refreshFromCard(groupID: group.id)
                }
                card.onGroupToggle = { [weak self] selectAll in
                    guard let self,
                          let index = self.groups.firstIndex(where: { $0.id == group.id })
                    else { return }
                    self.cards[index].setAllSelected(selectAll)
                    self.groups[index] = self.cards[index].currentGroup
                    self.updateFooter()
                }
                card.onInspect = { [weak self] item in
                    self?.inspect(item: item) { id, advice in
                        guard advice.level == CleanerAdviceLevel.keep else { return }
                        self?.deselect(itemID: id)
                    }
                }
                cards.append(card)
                views.append(card)
            }
        }

        for warning in warnings {
            views.append(makeCleanerWarningCard(warning) {
                CleanerPermissions.openFullDiskAccessSettings()
            })
        }
        setBody(views)
    }

    /// The card owns per-item selection; the page keeps the authoritative copy
    /// so the footer total stays in sync with the checkboxes.
    private func refreshFromCard(groupID: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }),
              let card = cards.first(where: { $0.groupID == groupID }) else { return }
        // Copy the card's selection only — re-applying the whole group would
        // rebuild every row view on each click.
        groups[index].items = card.currentGroup.items
        updateFooter()
    }

    /// AI said "建议保留": uncheck that item everywhere.
    private func deselect(itemID: UUID) {
        guard let index = groups.firstIndex(where: { $0.items.contains { $0.id == itemID } })
        else { return }
        cards[index].setItemSelected(id: itemID, selected: false)
        groups[index] = cards[index].currentGroup
        updateFooter()
    }

    private func emptyCard(message: String) -> CardView {
        let card = Theme.card()
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = Theme.body()
        label.textColor = .secondaryLabelColor
        label.widthAnchor.constraint(equalToConstant: contentWidth - Theme.cardPadding * 2)
            .isActive = true
        card.content.addArrangedSubview(label)
        return card
    }

    // MARK: - Selection

    private var selectedItems: [CleanItem] {
        groups.flatMap(\.selectedItems)
    }

    private func updateFooter() {
        let items = selectedItems
        let bytes = items.reduce(Int64(0)) { $0 + $1.byteSize }
        let hasSelection = !items.isEmpty
        setFooter(mode: .idle,
                  label: hasSelection
                    ? "已选 \(CleanerFormat.count(items.count)) · \(CleanerFormat.size(bytes))"
                    : "请勾选要清理的项目",
                  primaryTitle: "清理",
                  primaryEnabled: hasSelection,
                  action: hasSelection ? { [weak self] in self?.clean() } : nil)
    }

    // MARK: - Clean

    private func clean() {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let direct = items.filter { $0.policy == .direct }
        let directBytes = direct.reduce(Int64(0)) { $0 + $1.byteSize }
        // Deleting straight inside ~/.Trash is permanent, so say so explicitly
        // — the 废纸篓 group here bypasses the dedicated page's wording.
        let trashCount = items.filter { $0.url.path.hasPrefix(NSHomeDirectory() + "/.Trash/") }
            .count
        guard confirm(title: "清理选中的 \(items.count) 个项目？",
                      items: items,
                      note: trashCount > 0
                        ? "其中 \(trashCount) 项在废纸篓内，将永久删除且无法还原。" : nil) else {
            return
        }

        runDelete(title: "正在清理…") { progress in
            CleanerService.delete(items: items, progress: progress)
        } complete: { [weak self] result in
            guard let self else { return }
            self.toast("已释放 \(CleanerFormat.size(directBytes))")
            self.presentResult(result)
        }
    }

    private func presentResult(_ result: CleanResult) {
        var views: [NSView] = [makeCleanerHeader(
            title: "智能清理",
            subtitle: "本次清理已完成。可重新扫描确认剩余占用。")]
        views.append(makeCleanerResultBanner(result: result))
        views.append(emptyCard(message: "重新扫描可查看当前可清理的项目。"))
        setBody(views)
        setFooter(mode: .idle, label: "清理完成", primaryTitle: "重新扫描",
                  action: { [weak self] in self?.startScan() })
        CleanerLog.note("smart clean done direct=\(result.directCount) "
                        + "trashed=\(result.trashedCount) failed=\(result.failures.count)")
    }
}
