//
//  CleanerUninstallerPage.swift
//  jj-type
//
//  应用卸载: lists /Applications and ~/Applications with their REAL app icons,
//  then shows the files an app leaves behind (preferences, caches, support,
//  containers, launch agents), matched by bundle id only. Every leftover row
//  can be inspected or revealed in Finder. Everything — the bundle included —
//  moves to the Trash, so an accidental uninstall stays reversible.
//

import AppKit

@MainActor
final class CleanerUninstallerPage: CleanerBasePage {

    private var apps: [CleanApp] = []
    private var filtered: [CleanApp] = []
    private var selectedIndex: Int?
    private var warnings: [CleanWarning] = []
    private var didBuild = false

    private let searchCard = CleanerSearchBar()
    private let appsCard = CleanerFileCard()
    private let relatedCard = CleanerFileCard()
    private let relatedHeader = NSTextField(labelWithString: "")
    private let runningLabel = NSTextField(wrappingLabelWithString: "")

    override func pageDidAppear() {
        guard !didBuild else { return }
        didBuild = true
        buildPage()
        startScan()
    }
    override func startScanAgain() {
        startScan()
    }

    /// Re-mounts the search bar / list / related sections that the scanning
    /// placeholder replaced.
    override func finishScan() {
        _ = restoreAfterScan()
    }

    @discardableResult
    override func restoreAfterScan() -> Bool {
        guard didBuild else { return false }
        mountBody()
        return true
    }


    // MARK: - Layout

    private func buildPage() {
        // Wiring only ONCE — `mountBody` may run again after a scan, and
        // re-assigning these closures would double-fire every callback.
        searchCard.onChange = { [weak self] _ in self?.applyFilter() }
        pinWidth(searchCard, height: 38)

        appsCard.style = .selection
        appsCard.onSelectionChanged = { [weak self] ids in
            guard let self, let id = ids.first,
                  let index = self.filtered.firstIndex(where: { $0.id == id }) else { return }
            self.selectApp(at: index)
        }
        pinWidth(appsCard, height: 260)

        runningLabel.font = Theme.caption()
        runningLabel.textColor = .systemOrange
        runningLabel.maximumNumberOfLines = 2
        runningLabel.isHidden = true

        relatedHeader.font = Theme.sectionTitle()
        relatedHeader.textColor = .secondaryLabelColor
        relatedHeader.stringValue = "关联文件"

        relatedCard.onInspectItem = { [weak self] item in
            self?.inspect(item: item)
        }
        relatedCard.onSelectionChanged = { [weak self] ids in
            guard let self, let index = self.selectedIndex, index < self.filtered.count else {
                return
            }
            let appID = self.filtered[index].id
            for index2 in self.filtered[index].relatedItems.indices {
                let item = self.filtered[index].relatedItems[index2]
                let selected = ids.contains(item.id)
                self.filtered[index].relatedItems[index2].isSelected = selected
                // Mirror into `apps`: applyFilter() rebuilds `filtered` from
                // it, so a selection made here vanished on the next search.
                if let appIndex = self.apps.firstIndex(where: { $0.id == appID }),
                   let itemIndex = self.apps[appIndex].relatedItems
                    .firstIndex(where: { $0.id == item.id }) {
                    self.apps[appIndex].relatedItems[itemIndex].isSelected = selected
                }
            }
            self.updateFooterForSelection()
        }
        pinWidth(relatedCard, height: 170)

        mountBody()
        setFooter(mode: .idle, label: "选择一个应用", primaryTitle: "卸载",
                  primaryEnabled: false, action: nil)
    }

    /// (Re)installs the visible sections. The scanning placeholder swaps the
    /// whole body out, so this runs again when the scan ends or is cancelled.
    private func mountBody() {
        resetInspect()
        var views: [NSView] = [makeCleanerHeader(
            title: "应用卸载",
            subtitle: "选择应用后一并清理它的偏好、缓存与支持文件。"
                + "所有内容都会移到废纸篓，可以随时还原。"),
                               searchCard, appsCard]
        if !runningLabel.isHidden { views.append(runningLabel) }
        views.append(contentsOf: [relatedHeader, relatedCard])
        setBody(views)
    }

    // MARK: - Scan

    @objc func startScan() {
        let running = CleanerService.runningBundleIdentifiers()
        runScan(title: "正在扫描已安装的应用…") { progress in
            .uninstaller(CleanerScanner.scanApplications(runningBundleIDs: running,
                                                         progress: progress))
        } complete: { [weak self] output in
            guard let self, case let .uninstaller(result) = output else { return }
            self.apps = result.apps
            self.warnings = result.warnings
            self.applyFilter()
        }
    }

    private func applyFilter() {
        let query = searchCard.query.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            filtered = apps
        } else {
            // Match the display name, the bundle id ("com.google.chrome") and
            // the bundle file name — pinyin/initial search is out of scope.
            filtered = apps.filter { app in
                app.name.localizedCaseInsensitiveContains(query)
                    || (app.bundleIdentifier?.localizedCaseInsensitiveContains(query) ?? false)
                    || app.url.lastPathComponent.localizedCaseInsensitiveContains(query)
            }
        }
        // Preselect the first app: the page used to open on an empty
        // "关联文件" box with a disabled 卸载 button, which read as broken.
        selectedIndex = filtered.isEmpty ? nil : 0
        rebuildApps()
        rebuildRelated()
        if selectedIndex != nil {
            updateFooterForSelection()
        } else {
            setFooter(mode: .idle,
                      label: "没有可卸载的应用",
                      primaryTitle: "卸载", primaryEnabled: false, action: nil)
        }
    }

    private func rebuildApps() {
        let selected: Set<UUID> = {
            guard let index = selectedIndex, index < filtered.count else { return [] }
            return [filtered[index].id]
        }()
        appsCard.reload(filtered.map(Self.listItem(for:)),
                        selected: selected,
                        emptyMessage: "没有匹配的应用")
    }

    /// Apps reuse the file-list row: the bundle URL gives the real icon.
    /// The row MUST carry the app's own id, or the selection reported by the
    /// table can never be matched back to an app.
    private static func listItem(for app: CleanApp) -> CleanItem {
        CleanItem(url: app.url,
                  id: app.id,
                  displayName: app.name,
                  detail: appDetail(for: app),
                  byteSize: app.totalSize,
                  isDirectory: true,
                  lastAccess: nil,
                  policy: .trash,
                  kind: .app,
                  hint: app.isRunning
                    ? "正在运行"
                    : (app.relatedItems.isEmpty
                       ? "无关联文件" : "含 \(app.relatedItems.count) 个关联文件"),
                  isSelected: false)
    }

    private static func appDetail(for app: CleanApp) -> String {
        var parts: [String] = []
        if let version = app.version { parts.append("版本 \(version)") }
        parts.append(CleanerFormat.size(app.byteSize))
        if let id = app.bundleIdentifier { parts.append(id) }
        return parts.joined(separator: " · ")
    }

    // MARK: - Related files

    private func selectApp(at index: Int) {
        selectedIndex = index
        rebuildRelated()
        updateFooterForSelection()
    }

    private func rebuildRelated() {
        resetInspect()
        runningLabel.isHidden = true
        guard let index = selectedIndex, index < filtered.count else {
            relatedHeader.stringValue = "关联文件"
            relatedCard.reload([], selected: [], emptyMessage: "选择一个应用查看它的关联文件")
            return
        }
        let app = filtered[index]
        runningLabel.stringValue = app.isRunning
            ? "「\(app.name)」正在运行。建议先退出，卸载时 JJType 会尝试自动退出。"
            : ""
        runningLabel.isHidden = !app.isRunning

        relatedHeader.stringValue = "关联文件 · \(CleanerFormat.size(app.relatedSize))"
        let selected = Set(app.relatedItems.filter(\.isSelected).map(\.id))
        relatedCard.reload(app.relatedItems,
                           selected: selected,
                           emptyMessage: "没有找到该应用的关联文件")
    }

    private func updateFooterForSelection() {
        guard let index = selectedIndex, index < filtered.count else { return }
        let app = filtered[index]
        let relatedCount = app.selectedRelatedItems.count
        let total = app.byteSize + app.selectedRelatedItems.reduce(Int64(0)) { $0 + $1.byteSize }
        let label = relatedCount > 0
            ? "卸载「\(app.name)」· 应用 + \(relatedCount) 个关联文件 · \(CleanerFormat.size(total))"
            : "卸载「\(app.name)」· \(CleanerFormat.size(app.byteSize))"
        setFooter(mode: .idle, label: label, primaryTitle: "卸载",
                  primaryEnabled: true,
                  action: { [weak self] in self?.uninstallSelected() })
    }

    // MARK: - Uninstall

    private func uninstallSelected() {
        guard let index = selectedIndex, index < filtered.count else { return }
        let app = filtered[index]

        var items: [CleanItem] = []
        items.append(CleanItem(url: app.url,
                               displayName: app.name + ".app",
                               detail: "应用本体",
                               byteSize: app.byteSize,
                               isDirectory: true,
                               policy: .trash,
                               kind: .app,
                               hint: "应用本体，移到废纸篓后可还原",
                               isSelected: true))
        items.append(contentsOf: app.selectedRelatedItems)

        let bytes = items.reduce(Int64(0)) { $0 + $1.byteSize }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "卸载「\(app.name)」？"
        alert.informativeText = "应用与 \(items.count - 1) 个关联文件（合计 "
            + "\(CleanerFormat.size(bytes))）将移到废纸篓，可随时还原。"
        alert.addButton(withTitle: "卸载")
        alert.addButton(withTitle: "取消")
        alert.buttons.first?.keyEquivalent = ""
        alert.buttons.last?.keyEquivalent = "\r"
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        if app.isRunning, let bundleID = app.bundleIdentifier {
            CleanerService.quitApplication(bundleIdentifier: bundleID)
        }

        runDelete(title: "正在卸载…") { progress in
            CleanerService.delete(items: items, progress: progress)
        } complete: { [weak self] result in
            guard let self else { return }
            if result.failures.isEmpty {
                self.toast("「\(app.name)」已移到废纸篓")
                self.apps.removeAll { $0.id == app.id }
                self.applyFilter()
            } else {
                self.toast("\(result.failures.count) 项未能移动", symbol: "exclamationmark.triangle.fill")
                self.startScan()
            }
        }
    }
}

// MARK: - Search bar

/// Rounded search field card (System-Settings style grouped row).
final class CleanerSearchBar: NSView, NSSearchFieldDelegate {
    var onChange: ((String) -> Void)?

    /// Current text (the page reads this; the old code kept a SECOND,
    /// never-added `NSSearchField` and read that one — always empty, so the
    /// filter looked dead).
    var query: String { field.stringValue }

    private let field = NSSearchField()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        field.placeholderString = "搜索应用"
        field.font = Theme.body()
        field.translatesAutoresizingMaskIntoConstraints = false
        // Delegate (not target/action): target/action only fires on Return
        // or when the user pauses, so typing showed nothing until Enter.
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.cornerRadius = Theme.cornerRadius
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
    }

    func controlTextDidChange(_ obj: Notification) {
        onChange?(field.stringValue)
    }
}
