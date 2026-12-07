//
//  CleanerPrivacyPage.swift
//  jj-type
//
//  隐私清理: browser caches and history. Caches are checked by default;
//  history is never checked by default and always carries an
//  "unrecoverable" note. History files live inside TCC-protected folders, so
//  the items carry `allowSensitive` to pass the subtree guard.
//

import AppKit

final class CleanerPrivacyPage: CleanerBasePage {

    private var groups: [CleanGroup] = []
    private var cards: [CleanerGroupCard] = []
    private var warnings: [CleanWarning] = []

    override func pageDidAppear() {
        guard cards.isEmpty else { return }
        startScan()
    }
    override func startScanAgain() {
        startScan()
    }


    @objc func startScan() {
        let running = CleanerService.runningBundleIdentifiers()
        runScan(title: "正在扫描浏览器数据…") { progress in
            .privacy(CleanerScanner.scanPrivacy(runningBundleIDs: running, progress: progress))
        } complete: { [weak self] output in
            guard let self, case let .privacy(result) = output else { return }
            self.apply(result)
        }
    }

    private func apply(_ result: PrivacyScanResult) {
        groups = result.groups
        warnings = result.warnings
        cards.removeAll()
        resetInspect()

        var views: [NSView] = [makeCleanerHeader(
            title: "隐私清理",
            subtitle: "清除浏览器缓存与历史记录。历史记录删除后无法恢复，"
                + "因此默认不勾选。点击任意一行可以查看它的位置。")]

        if groups.isEmpty {
            let card = Theme.card()
            let label = NSTextField(wrappingLabelWithString: "没有找到可清理的浏览器数据。")
            label.font = Theme.body()
            label.textColor = .secondaryLabelColor
            label.widthAnchor.constraint(equalToConstant: contentWidth - Theme.cardPadding * 2)
                .isActive = true
            card.content.addArrangedSubview(label)
            views.append(card)
        } else {
            for group in groups {
                let card = CleanerGroupCard(group: group, width: contentWidth)
                card.onSelectionChanged = { [weak self] _ in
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
        updateFooter()
    }

    private func refreshFromCard(groupID: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }),
              let card = cards.first(where: { $0.groupID == groupID }) else { return }
        // Copy the selection back; never re-apply the group (that rebuilt the
        // whole row stack on every click).
        groups[index].items = card.currentGroup.items
        updateFooter()
    }

    private func deselect(itemID: UUID) {
        guard let index = groups.firstIndex(where: { $0.items.contains { $0.id == itemID } })
        else { return }
        cards[index].setItemSelected(id: itemID, selected: false)
        groups[index] = cards[index].currentGroup
        updateFooter()
    }

    private var selectedItems: [CleanItem] { groups.flatMap(\.selectedItems) }

    private func updateFooter() {
        let items = selectedItems
        let bytes = items.reduce(Int64(0)) { $0 + $1.byteSize }
        let hasSelection = !items.isEmpty
        setFooter(mode: .idle,
                  label: hasSelection
                    ? "已选 \(CleanerFormat.count(items.count)) · \(CleanerFormat.size(bytes))"
                    : "缓存已默认勾选，历史记录请按需选择",
                  primaryTitle: "清理",
                  primaryEnabled: hasSelection,
                  action: hasSelection ? { [weak self] in self?.clean() } : nil)
    }

    private func clean() {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let hasHistory = items.contains { $0.displayName.hasPrefix("历史记录") }
        guard confirm(title: "清理选中的 \(items.count) 项浏览器数据？",
                      items: items,
                      note: hasHistory ? "历史记录删除后不可恢复。" : nil) else { return }

        runDelete(title: "正在清理浏览器数据…") { progress in
            CleanerService.delete(items: items, progress: progress)
        } complete: { [weak self] result in
            guard let self else { return }
            if result.failures.isEmpty {
                self.toast("已释放 \(CleanerFormat.size(result.freedBytes))")
            } else {
                self.toast("\(result.failures.count) 项未能删除", symbol: "exclamationmark.triangle.fill")
            }
            // Keep ONLY what survived: re-applying the pre-delete groups
            // resurrected every deleted row, and a second 清理 then failed on
            // paths that no longer existed.
            let failedPaths = Set(result.failures.map { $0.url.standardizedFileURL.path })
            var kept = self.groups
            for index in kept.indices {
                kept[index].items.removeAll { item in
                    item.isSelected
                        && !failedPaths.contains(item.url.standardizedFileURL.path)
                }
            }
            kept.removeAll { $0.items.isEmpty }
            self.groups = kept
            self.apply(PrivacyScanResult(groups: kept, warnings: self.warnings))
        }
    }
}
