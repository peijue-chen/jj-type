//
//  ShareSettingsPage.swift
//  jj-type
//
//  「共享」settings page. Self-contained scroll container (same shape as the
//  网络守护 page): service card with QR code + access code, the shared-content
//  list, and vault sources. Source pickers live here; the actual copy/link
//  work is delegated to ShareService.
//

import AppKit

private struct LocationEntry: Sendable {
    let url: URL
    let isFolder: Bool
    let size: Int64?
}

@MainActor
final class ShareSettingsPage: NSObject, NSTextViewDelegate {
    let view: NSScrollView

    private let service: ShareService
    private let vaultManager: VaultManager

    private static let contentWidth: CGFloat = 540
    private static let cardContentWidth: CGFloat = contentWidth - Theme.cardPadding * 2

    private let toggle = NSButton(checkboxWithTitle: "启用局域网共享", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let addressLabel = NSTextField(labelWithString: "")
    private let codeLabel = NSTextField(wrappingLabelWithString: "")
    private let qrBox = NSView()
    private let qrView = NSImageView()
    private let copyButton = Theme.button("复制访问链接", symbol: "link")
    private let restartButton = Theme.button("重启服务", symbol: "arrow.clockwise")

    private let itemsStack = NSStackView()
    private let vaultStack = NSStackView()
    private let locationLabel = NSTextField(labelWithString: "")
    private let resetLocationButton = Theme.button("恢复默认", symbol: "arrow.uturn.backward")
    private let uploadsToggle = NSButton(checkboxWithTitle: "允许访客上传文件到共享文件夹", target: nil, action: nil)

    private let textView = NSTextView()
    private let textStatusLabel = NSTextField(labelWithString: "")
    private let textSaveButton = Theme.primaryButton("保存文字", symbol: "checkmark")
    private let textClearButton = Theme.button("清空", symbol: "trash")
    private var textDirty = false
    private var isUpdatingText = false
    private var locationPollTimer: Timer?
    private var lastLocationSignature = ""
    private var locationEntries: [LocationEntry] = []
    private var locationScanInFlight = false
    private var locationScanQueued = false

    private var unlockSheet: VaultUnlockSheet?
    private var accessSheet: ShareItemAccessSheet?
    private var lastLink: String?

    init(service: ShareService, vaultManager: VaultManager) {
        self.service = service
        self.vaultManager = vaultManager
        self.view = NSScrollView()
        super.init()
        build()
        refresh()
        NotificationCenter.default.addObserver(
            self, selector: #selector(serviceChanged),
            name: .shareServiceChanged, object: nil)
        // Safety net for the location listing: kqueue on a directory can miss
        // some writes (especially nested guest uploads), so check the folder
        // signature periodically while the page is on screen.
        weak var page = self
        let timer = Timer(timeInterval: 1.2, repeats: true) { _ in
            Task { @MainActor in page?.pollLocationIfNeeded() }
        }
        RunLoop.main.add(timer, forMode: .common)
        locationPollTimer = timer
    }

    deinit {
        locationPollTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Build

    private func build() {
        view.hasVerticalScroller = true
        view.autohidesScrollers = true
        view.drawsBackground = false
        view.borderType = .noBorder
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: 520).isActive = true

        let document = NSView()
        document.translatesAutoresizingMaskIntoConstraints = false
        view.documentView = document

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: view.contentView.widthAnchor),
        ])

        for card in [serviceCard(), locationCard(), textCard(), itemsCard(), vaultCard()] {
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        }
    }

    private func serviceCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("服务"))

        toggle.target = self
        toggle.action = #selector(toggleChanged(_:))
        card.content.addArrangedSubview(toggle)

        statusLabel.font = Theme.bodyMedium()
        statusLabel.maximumNumberOfLines = 0
        statusLabel.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(statusLabel)

        addressLabel.font = Theme.mono()
        addressLabel.lineBreakMode = .byTruncatingMiddle
        addressLabel.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(addressLabel)

        qrBox.translatesAutoresizingMaskIntoConstraints = false
        qrBox.wantsLayer = true
        qrBox.layer?.backgroundColor = NSColor.white.cgColor
        qrBox.layer?.cornerRadius = 10
        qrBox.widthAnchor.constraint(equalToConstant: 172).isActive = true
        qrBox.heightAnchor.constraint(equalToConstant: 172).isActive = true
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.translatesAutoresizingMaskIntoConstraints = false
        qrBox.addSubview(qrView)
        NSLayoutConstraint.activate([
            qrView.leadingAnchor.constraint(equalTo: qrBox.leadingAnchor, constant: 10),
            qrView.trailingAnchor.constraint(equalTo: qrBox.trailingAnchor, constant: -10),
            qrView.topAnchor.constraint(equalTo: qrBox.topAnchor, constant: 10),
            qrView.bottomAnchor.constraint(equalTo: qrBox.bottomAnchor, constant: -10),
        ])
        card.content.addArrangedSubview(qrBox)

        codeLabel.font = Theme.caption()
        codeLabel.textColor = .secondaryLabelColor
        codeLabel.maximumNumberOfLines = 0
        codeLabel.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(codeLabel)

        copyButton.target = self
        copyButton.action = #selector(copyLink)
        restartButton.target = self
        restartButton.action = #selector(restartService)
        let buttons = NSStackView(views: [copyButton, restartButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        card.content.addArrangedSubview(buttons)

        card.content.addArrangedSubview(hint(
            "手机与 Mac 连接同一个 Wi-Fi，用相机扫二维码即可打开共享页面（二维码里已包含访问码）；"
            + "也可以手动输入上方网址 + 访问码。退出 JJType 后共享自动停止。"))
        return card
    }

    private func locationCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("共享位置"))

        locationLabel.font = Theme.mono()
        locationLabel.lineBreakMode = .byTruncatingMiddle
        locationLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        locationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let open = Theme.button("打开", symbol: "arrow.up.forward.app")
        open.target = self
        open.action = #selector(openShareLocation)
        let choose = Theme.button("选择…", symbol: "folder")
        choose.target = self
        choose.action = #selector(chooseShareLocation)
        resetLocationButton.target = self
        resetLocationButton.action = #selector(resetShareLocation)

        let buttons = NSStackView(views: [open, choose, resetLocationButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [locationLabel, buttons])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(row)

        uploadsToggle.target = self
        uploadsToggle.action = #selector(uploadsChanged(_:))
        card.content.addArrangedSubview(uploadsToggle)

        card.content.addArrangedSubview(hint(
            "复制模式的副本保存在这里，访客首页也会显示这个文件夹。"
            + "你可以直接在 Finder 里往里拖入或删除文件，网页刷新后即可看到。"
            + "开启访客上传后，访客网页会出现「上传文件」按钮，上传的文件只会写入这个共享文件夹"
            + "（因此需要先选择一个共享位置，使用应用默认目录时无法上传）。"
            + "未指定时使用应用的默认目录。"))
        return card
    }

    private func textCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("文字共享"))

        let width = Self.cardContentWidth - 2
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 132).isActive = true

        textView.frame = NSRect(x: 0, y: 0, width: width, height: 132)
        textView.minSize = NSSize(width: width, height: 132)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = Theme.body()
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 7, height: 7)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: width,
                                                        height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        scroll.documentView = textView
        card.content.addArrangedSubview(scroll)

        textStatusLabel.font = Theme.caption()
        textStatusLabel.textColor = .secondaryLabelColor
        textStatusLabel.lineBreakMode = .byTruncatingTail
        textStatusLabel.widthAnchor.constraint(equalToConstant: width).isActive = true
        card.content.addArrangedSubview(textStatusLabel)

        textSaveButton.target = self
        textSaveButton.action = #selector(saveSharedText)
        textClearButton.target = self
        textClearButton.action = #selector(clearSharedText)
        let buttons = NSStackView(views: [textSaveButton, textClearButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        card.content.addArrangedSubview(buttons)

        card.content.addArrangedSubview(hint(
            "像一块共享便签：网页上会显示这里的文字，访客也可以直接在页面上编辑、保存或清空；"
            + "访客在网页上修改后，这里也会同步显示最新内容。"))
        return card
    }

    private func itemsCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("共享内容"))

        let addFile = Theme.button("添加文件…", symbol: "doc.badge.plus")
        addFile.target = self
        addFile.action = #selector(addFiles)
        let addFolder = Theme.button("添加文件夹…", symbol: "folder.badge.plus")
        addFolder.target = self
        addFolder.action = #selector(addFolders)
        let buttons = NSStackView(views: [addFile, addFolder])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        card.content.addArrangedSubview(buttons)

        itemsStack.orientation = .vertical
        itemsStack.alignment = .leading
        itemsStack.spacing = 10
        itemsStack.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(itemsStack)

        card.content.addArrangedSubview(hint(
            "共享位置里手动放入的文件会自动列在这张卡片里（实时更新，也可以在行尾点删除按钮移到废纸篓）。"
            + "「复制」会把副本放进共享目录：不占原文件位置、原文件删除后仍可共享，访客可以在网页上删除副本（会移入共享废纸篓）。"
            + "「链接」只共享原文件的访问入口：不占额外空间，但访客只能浏览 / 下载 / 播放，不能删除；原文件移走后共享失效。"
            + "每项共享还可以点钥匙图标设置单独的访问密码和有效期；支持打包下载文件夹（ZIP）。"))
        return card
    }

    private func vaultCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("保险箱来源"))

        vaultStack.orientation = .vertical
        vaultStack.alignment = .leading
        vaultStack.spacing = 10
        vaultStack.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(vaultStack)

        card.content.addArrangedSubview(hint(
            "解锁后的保险箱可以选其中文件或文件夹作为共享源，只支持「链接」——不会把解密后的内容复制到共享目录。"
            + "保险箱一旦锁定或卸载，对应共享立即变为不可用，解锁后自动恢复。"))
        return card
    }

    // MARK: - Refresh

    func refresh(triggerScan: Bool = true) {
        toggle.state = service.store.isEnabled ? .on : .off
        uploadsToggle.state = service.store.uploadsEnabled ? .on : .off
        refreshLocationRow()
        refreshSharedText()
        rebuildItemRows()
        rebuildVaultRows()
        refreshServiceState()
        if triggerScan { requestLocationScan() }
    }

    private func refreshSharedText() {
        if !textDirty {
            isUpdatingText = true
            textView.string = service.sharedText
            isUpdatingText = false
        }
        updateSharedTextStatus()
    }

    private func updateSharedTextStatus() {
        let content = textView.string
        let stored = service.sharedText
        textSaveButton.isEnabled = content != stored
        textClearButton.isEnabled = !content.isEmpty || !stored.isEmpty
        if content.isEmpty {
            textStatusLabel.stringValue = "暂无内容 · 访客也可以在网页上写入文字"
        } else if textDirty || content != stored {
            textStatusLabel.stringValue = "共 \(content.count) 字 · 有未保存的修改"
        } else if let updated = service.sharedTextUpdatedAt {
            textStatusLabel.stringValue = "共 \(content.count) 字 · 最后更新 \(ShareFormat.date(updated))"
        } else {
            textStatusLabel.stringValue = "共 \(content.count) 字"
        }
    }

    func textDidChange(_ notification: Notification) {
        guard !isUpdatingText,
              (notification.object as? NSTextView) === textView else { return }
        textDirty = true
        updateSharedTextStatus()
    }

    nonisolated private static func locationSignature(_ entries: [LocationEntry]) -> String {
        entries.map { "\($0.url.path)|\($0.isFolder)|\($0.size ?? -1)" }
            .joined(separator: "\n")
    }

    private func pollLocationIfNeeded() {
        guard view.window?.isVisible == true, service.hasCustomLocation else { return }
        requestLocationScan()
    }

    /// Enumerates the share location off the main thread (it can be a huge
    /// folder). Polling only schedules a scan when the previous one finished.
    private func requestLocationScan() {
        guard service.hasCustomLocation else {
            locationEntries = []
            lastLocationSignature = ""
            return
        }
        guard !locationScanInFlight else {
            locationScanQueued = true
            return
        }
        locationScanInFlight = true
        let location = service.shareLocation
        let managedPaths = Set(service.store.items.compactMap { item -> String? in
            guard item.mode == .copy, let path = item.storagePath else { return nil }
            return URL(fileURLWithPath: path).standardizedFileURL.path
        })
        DispatchQueue.global(qos: .utility).async {
            let entries = Self.scanShareLocation(at: location, managedPaths: managedPaths)
            let signature = Self.locationSignature(entries)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.locationScanInFlight = false
                if self.service.hasCustomLocation, self.service.shareLocation == location {
                    let changed = signature != self.lastLocationSignature
                    self.locationEntries = entries
                    if changed {
                        self.lastLocationSignature = signature
                        if self.view.window?.isVisible == true {
                            self.refresh(triggerScan: false)
                        } else {
                            self.rebuildItemRows()
                        }
                    }
                }
                if self.locationScanQueued {
                    self.locationScanQueued = false
                    self.requestLocationScan()
                }
            }
        }
    }

    private func refreshLocationRow() {
        let path = service.shareLocation.path
        locationLabel.stringValue = (path as NSString).abbreviatingWithTildeInPath
        locationLabel.toolTip = path
        resetLocationButton.isHidden = !service.hasCustomLocation
    }

    private func refreshServiceState() {
        if service.isRunning, let link = service.accessLink {
            statusLabel.stringValue = "正在共享 · \(service.store.items.count) 项内容"
            statusLabel.textColor = .labelColor
            addressLabel.stringValue = service.displayAddress ?? ""
            codeLabel.stringValue = "访问码 \(service.accessCode) · 同一 Wi-Fi 下的设备可访问"
            copyButton.isEnabled = true
            restartButton.isEnabled = true
            qrBox.isHidden = false
            if lastLink != link {
                lastLink = link
                if let image = try? QRService.generateQR(for: link) {
                    qrView.image = NSImage(cgImage: image,
                                           size: NSSize(width: 152, height: 152))
                }
            }
        } else {
            lastLink = nil
            qrBox.isHidden = true
            copyButton.isEnabled = false
            restartButton.isEnabled = service.store.isEnabled
            addressLabel.stringValue = ""
            codeLabel.stringValue = ""
            if let error = service.lastError {
                statusLabel.stringValue = error
                statusLabel.textColor = .systemRed
            } else if service.store.isEnabled && service.displayAddress == nil {
                statusLabel.stringValue = "未检测到局域网地址，请确认已连接 Wi-Fi 或有线网络"
                statusLabel.textColor = .systemOrange
            } else if service.store.isEnabled {
                statusLabel.stringValue = "服务未启动"
                statusLabel.textColor = .secondaryLabelColor
            } else {
                statusLabel.stringValue = "未启用"
                statusLabel.textColor = .secondaryLabelColor
            }
        }
    }

    private func rebuildItemRows() {
        for subview in itemsStack.arrangedSubviews {
            itemsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        var hasContent = false
        // Files the user dropped into the share location by hand (watched by
        // ShareService) are listed FIRST: they are what guests see right away.
        if service.hasCustomLocation {
            let entries = locationEntries
            if !entries.isEmpty {
                itemsStack.addArrangedSubview(sectionLabel(
                    "共享位置中的文件 · \(entries.count) 项"))
                for entry in entries {
                    itemsStack.addArrangedSubview(makeLocationRow(entry))
                }
                hasContent = true
            }
        } else {
            lastLocationSignature = ""
        }
        if !service.store.items.isEmpty {
            if hasContent {
                itemsStack.addArrangedSubview(sectionLabel(
                    "手动添加的共享 · \(service.store.items.count) 项"))
            }
            for item in service.store.items {
                itemsStack.addArrangedSubview(makeItemRow(item))
            }
            hasContent = true
        }
        if !hasContent {
            itemsStack.addArrangedSubview(hint("还没有共享内容。点击上方按钮添加文件或文件夹。"))
        }
    }

    /// Top-level contents of the share location, folders first. COPY payloads
    /// belonging to a configured item are skipped: they already have their own
    /// row below (with the same trash action), and listing them twice read as
    /// duplicated entries.
    nonisolated private static func scanShareLocation(at location: URL,
                                                      managedPaths: Set<String>) -> [LocationEntry] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: location,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            return []
        }
        var entries: [LocationEntry] = []
        for url in children {
            guard !url.lastPathComponent.hasPrefix("."),
                  !managedPaths.contains(url.standardizedFileURL.path),
                  let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isDirectory == true {
                entries.append(LocationEntry(url: url, isFolder: true, size: nil))
            } else if values.isRegularFile == true {
                entries.append(LocationEntry(url: url, isFolder: false,
                                             size: Int64(values.fileSize ?? 0)))
            }
        }
        entries.sort { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.url.lastPathComponent.localizedStandardCompare(
                right.url.lastPathComponent) == .orderedAscending
        }
        return entries
    }

    private func sectionLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = Theme.caption()
        label.textColor = .secondaryLabelColor
        label.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        return label
    }

    private func makeLocationRow(_ entry: LocationEntry) -> NSView {
        let tile = IconTileView(symbol: entry.isFolder ? "folder.fill" : "doc.fill",
                                side: 30,
                                colors: entry.isFolder
                                    ? [NSColor(srgbRed: 0.10, green: 0.52, blue: 0.78, alpha: 1),
                                       NSColor(srgbRed: 0.30, green: 0.72, blue: 0.98, alpha: 1)]
                                    : [NSColor(srgbRed: 0.36, green: 0.40, blue: 0.47, alpha: 1),
                                       NSColor(srgbRed: 0.55, green: 0.60, blue: 0.68, alpha: 1)])
        let nameLabel = NSTextField(labelWithString: entry.url.lastPathComponent)
        nameLabel.font = Theme.bodyMedium()
        nameLabel.lineBreakMode = .byTruncatingMiddle
        var detail = entry.isFolder ? "文件夹" : "文件"
        if let size = entry.size { detail += " · " + ShareFormat.size(size) }
        detail += " · 访客可浏览"
        let detailLabel = NSTextField(labelWithString: detail)
        detailLabel.font = Theme.caption()
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingMiddle
        let textStack = NSStackView(views: [nameLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let reveal = Theme.iconButton(symbol: "folder", toolTip: "在 Finder 中显示")
        reveal.identifier = NSUserInterfaceItemIdentifier(
            "share-location-reveal." + entry.url.path)
        reveal.target = self
        reveal.action = #selector(revealLocationEntry(_:))

        let trash = Theme.iconButton(symbol: "trash", toolTip: "移到废纸篓")
        trash.identifier = NSUserInterfaceItemIdentifier(
            "share-location-trash." + entry.url.path)
        trash.target = self
        trash.action = #selector(trashLocationEntry(_:))

        let row = NSStackView(views: [tile, textStack, reveal, trash])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        return row
    }

    @objc private func revealLocationEntry(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              raw.hasPrefix("share-location-reveal.") else { return }
        let path = String(raw.dropFirst("share-location-reveal.".count))
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func trashLocationEntry(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              raw.hasPrefix("share-location-trash.") else { return }
        let path = String(raw.dropFirst("share-location-trash.".count))
        let url = URL(fileURLWithPath: path)
        // Already gone (deleted in Finder between scan and click): nothing to
        // ask, just re-render.
        guard FileManager.default.fileExists(atPath: path) else {
            refresh()
            return
        }
        let alert = NSAlert()
        alert.messageText = "把「\(url.lastPathComponent)」移到废纸篓？"
        alert.informativeText = "它会从局域网共享中消失，之后可从废纸篓恢复。"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        refresh()
    }

    private func makeItemRow(_ item: ShareItem) -> NSView {
        let prepared = !service.isPreparing(item.id)
        let availability = service.availability(for: item)
        let tile = IconTileView(symbol: item.isFolder ? "folder.fill" : "doc.fill",
                                side: 30,
                                colors: item.isFolder
                                    ? [NSColor(srgbRed: 0.10, green: 0.52, blue: 0.78, alpha: 1),
                                       NSColor(srgbRed: 0.30, green: 0.72, blue: 0.98, alpha: 1)]
                                    : [NSColor(srgbRed: 0.36, green: 0.40, blue: 0.47, alpha: 1),
                                       NSColor(srgbRed: 0.55, green: 0.60, blue: 0.68, alpha: 1)])

        let nameLabel = NSTextField(labelWithString: item.name)
        nameLabel.font = Theme.bodyMedium()
        nameLabel.lineBreakMode = .byTruncatingMiddle

        var parts: [String] = []
        if !prepared {
            parts.append("正在复制…")
        } else {
            parts.append(item.mode == .copy ? "复制 · 访客可删除" : "链接 · 访客只读")
            if let size = item.sizeBytes {
                parts.append(ShareFormat.size(size))
            }
            if let vaultID = item.vaultID {
                let vaultName = vaultManager.vaults.first(where: { $0.id == vaultID })?.name
                parts.append("保险箱「\(vaultName ?? "未知")」")
            }
            if let code = item.accessCode, !code.isEmpty {
                parts.append("访问密码 \(String(repeating: "•", count: max(4, min(code.count, 8))))")
            }
            if let expiresAt = item.expiresAt {
                if item.isExpired() {
                    parts.append("已过期")
                } else {
                    parts.append("有效至 \(ShareFormat.date(expiresAt))")
                }
            }
        }
        let detailLabel = NSTextField(labelWithString: parts.joined(separator: " · "))
        detailLabel.font = Theme.caption()
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingMiddle

        let textStack = NSStackView(views: [nameLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 6
        controls.setContentHuggingPriority(.required, for: .horizontal)

        if prepared, let reason = availability.reason {
            let warn = NSTextField(labelWithString: reason)
            warn.font = Theme.caption()
            warn.textColor = .systemOrange
            controls.addArrangedSubview(warn)
        }

        let access = Theme.iconButton(symbol: "key", toolTip: "访问密码与有效期")
        access.identifier = NSUserInterfaceItemIdentifier("share-access." + item.id.uuidString)
        access.target = self
        access.action = #selector(editItemAccess(_:))
        access.isEnabled = prepared
        controls.addArrangedSubview(access)

        if availability.path != nil {
            let reveal = Theme.iconButton(symbol: "folder", toolTip: "在 Finder 中显示")
            reveal.identifier = NSUserInterfaceItemIdentifier("share-reveal." + item.id.uuidString)
            reveal.target = self
            reveal.action = #selector(revealItem(_:))
            controls.addArrangedSubview(reveal)
        }

        let remove = Theme.iconButton(symbol: "trash", toolTip: "从共享移除")
        remove.identifier = NSUserInterfaceItemIdentifier("share-remove." + item.id.uuidString)
        remove.target = self
        remove.action = #selector(removeItem(_:))
        remove.isEnabled = prepared
        controls.addArrangedSubview(remove)

        let row = NSStackView(views: [tile, textStack, controls])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        return row
    }

    private func rebuildVaultRows() {
        for subview in vaultStack.arrangedSubviews {
            vaultStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        // List EVERY vault, not only the mounted ones: "没有保险箱" for a
        // locked but existing vault looked like the record was lost.
        let vaults = vaultManager.vaults
        if vaults.isEmpty {
            vaultStack.addArrangedSubview(hint(
                "还没有创建保险箱。先到「保险箱」页面新建，解锁后即可在这里添加共享源。"))
            return
        }
        for vault in vaults {
            vaultStack.addArrangedSubview(makeVaultRow(vault))
        }
    }

    private func makeVaultRow(_ vault: Vault) -> NSView {
        let mounted = vaultManager.isMounted(vault)
        let imageExists = FileManager.default.fileExists(atPath: vault.imagePath)
        let tile = IconTileView(symbol: mounted ? "lock.open.fill" : "lock.shield.fill", side: 30,
                                colors: [Theme.accentDeep, Theme.accent])
        let nameLabel = NSTextField(labelWithString: vault.name)
        nameLabel.font = Theme.bodyMedium()
        nameLabel.lineBreakMode = .byTruncatingTail
        let detail: String
        if mounted {
            detail = "已解锁 · " + (vaultManager.mountPoint(for: vault) ?? "")
        } else if imageExists {
            detail = "已锁定 · 解锁后可以选择其中的文件或文件夹"
        } else {
            detail = "文件缺失 · 保险箱文件可能已被移除"
        }
        let detailLabel = NSTextField(labelWithString: detail)
        detailLabel.font = Theme.caption()
        detailLabel.textColor = mounted ? .secondaryLabelColor : .systemOrange
        detailLabel.lineBreakMode = .byTruncatingMiddle
        let textStack = NSStackView(views: [nameLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 6
        controls.setContentHuggingPriority(.required, for: .horizontal)
        if mounted {
            let addFile = Theme.button("文件…", symbol: "doc.badge.plus")
            addFile.identifier = NSUserInterfaceItemIdentifier("sharevault-file." + vault.id.uuidString)
            addFile.target = self
            addFile.action = #selector(addVaultFile(_:))
            let addFolder = Theme.button("文件夹…", symbol: "folder.badge.plus")
            addFolder.identifier = NSUserInterfaceItemIdentifier("sharevault-folder." + vault.id.uuidString)
            addFolder.target = self
            addFolder.action = #selector(addVaultFolder(_:))
            controls.addArrangedSubview(addFile)
            controls.addArrangedSubview(addFolder)
        } else if imageExists {
            let unlock = Theme.button("解锁…", symbol: "lock.open")
            unlock.identifier = NSUserInterfaceItemIdentifier("sharevault-unlock." + vault.id.uuidString)
            unlock.target = self
            unlock.action = #selector(unlockVault(_:))
            controls.addArrangedSubview(unlock)
        }

        let row = NSStackView(views: [tile, textStack, controls])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        return row
    }

    // MARK: - Actions

    @objc private func serviceChanged() {
        // Rebuild on the next run-loop turn: the notification can be posted
        // from inside a control (row button) that is about to be removed.
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    @objc private func toggleChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        sender.isEnabled = false
        Task { [weak self] in
            await ShareService.shared.setEnabled(enabled)
            sender.isEnabled = true
            self?.refresh()
        }
    }

    @objc private func copyLink() {
        guard let link = service.accessLink else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        let alert = NSAlert()
        alert.messageText = "已复制访问链接"
        alert.informativeText = link
        alert.runModal()
    }

    @objc private func openShareLocation() {
        let location = service.shareLocation
        try? FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        NSWorkspace.shared.open(location)
    }

    @objc private func chooseShareLocation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = service.shareLocation
        panel.message = "选择共享位置：复制模式的副本会保存在这里，访客也能浏览这个文件夹"
        panel.prompt = "使用此文件夹"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try service.setShareLocation(url)
        } catch {
            presentError(error.localizedDescription)
        }
        refresh()
    }

    @objc private func resetShareLocation() {
        do {
            try service.setShareLocation(nil)
        } catch {
            presentError(error.localizedDescription)
        }
        refresh()
    }

    @objc private func uploadsChanged(_ sender: NSButton) {
        service.setUploadsEnabled(sender.state == .on)
    }

    @objc private func saveSharedText() {
        service.updateSharedText(textView.string)
        textDirty = false
        refresh()
    }

    @objc private func clearSharedText() {
        if !textView.string.isEmpty || !service.sharedText.isEmpty {
            let alert = NSAlert()
            alert.messageText = "清空共享文字？"
            alert.informativeText = "网页上的文字内容会被清空，访客也会看到「暂无文字内容」。"
            alert.addButton(withTitle: "清空")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        service.clearSharedText()
        isUpdatingText = true
        textView.string = ""
        isUpdatingText = false
        textDirty = false
        refresh()
    }

    @objc private func editItemAccess(_ sender: NSButton) {
        guard let id = uuid(from: sender, prefix: "share-access."),
              let item = service.store.items.first(where: { $0.id == id }) else {
            refresh()
            return
        }
        accessSheet = nil
        let sheet = ShareItemAccessSheet(item: item)
        sheet.onSave = { [weak self] code, expiresAt in
            self?.service.updateItemAccess(id: item.id, accessCode: code, expiresAt: expiresAt)
            self?.refresh()
        }
        sheet.onClose = { [weak self] in
            self?.accessSheet = nil
            self?.refresh()
        }
        accessSheet = sheet
        sheet.showWindow(nil)
    }

    @objc private func restartService() {
        Task { [weak self] in
            await ShareService.shared.restart()
            self?.refresh()
        }
    }

    @objc private func addFiles() {
        chooseSources(folder: false)
    }

    @objc private func addFolders() {
        chooseSources(folder: true)
    }

    private func chooseSources(folder: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        panel.allowsMultipleSelection = true
        panel.message = folder ? "选择要共享的文件夹" : "选择要共享的文件"
        panel.prompt = "添加"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        addWithModeChoice(panel.urls)
    }

    private func addWithModeChoice(_ urls: [URL]) {
        let alert = NSAlert()
        alert.messageText = "选择共享方式"
        alert.informativeText = "复制：把副本放进共享目录，访客可删除副本，原文件完全不受影响。\n"
            + "仅链接：不占额外空间，访客只能浏览 / 下载 / 播放，不能删除。"
        alert.addButton(withTitle: "复制到共享目录")
        alert.addButton(withTitle: "仅使用链接")
        alert.addButton(withTitle: "取消")
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else {
            return
        }
        let copyMode = response == .alertFirstButtonReturn
        Task { [weak self] in
            var failures: [String] = []
            for url in urls {
                do {
                    if copyMode {
                        try await ShareService.shared.addCopy(url)
                    } else {
                        try ShareService.shared.addLink(url)
                    }
                } catch {
                    failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            self?.refresh()
            if !failures.isEmpty {
                let failure = NSAlert()
                failure.messageText = "部分内容未能添加"
                failure.informativeText = failures.joined(separator: "\n")
                failure.runModal()
            }
        }
    }

    @objc private func addVaultFile(_ sender: NSButton) {
        chooseVaultSources(sender: sender, folder: false)
    }

    @objc private func addVaultFolder(_ sender: NSButton) {
        chooseVaultSources(sender: sender, folder: true)
    }

    @objc private func unlockVault(_ sender: NSButton) {
        guard let vault = vault(for: sender, prefix: "sharevault-unlock.") else {
            presentError("保险箱状态已变化，请刷新后重试")
            refresh()
            return
        }
        unlockSheet = nil
        let sheet = VaultUnlockSheet(vault: vault, manager: vaultManager)
        sheet.onClose = { [weak self] in
            self?.unlockSheet = nil
            // Mount state changes also arrive via vaultManager.onChange;
            // refresh here so the row flips even if the notification is late.
            self?.refresh()
        }
        unlockSheet = sheet
        sheet.showWindow(nil)
    }

    private func chooseVaultSources(sender: NSButton, folder: Bool) {
        // Identifiers are "sharevault-file.<uuid>" / "sharevault-folder.<uuid>";
        // the uuid must be parsed with the EXACT prefix or every click here
        // reads as a stale row and never opens the picker.
        guard let vault = vault(for: sender,
                                prefix: folder ? "sharevault-folder." : "sharevault-file.") else {
            // The row can outlive a store change; never fail silently.
            presentError("保险箱状态已变化，请刷新后重试")
            refresh()
            return
        }
        guard let mount = vaultManager.mountPoint(for: vault) else {
            // Auto-lock can fire between drawing the row and the click.
            DiagnosticLog.note("vault source click on locked vault \(vault.name)",
                               file: "vault.log")
            refresh()
            presentError("「\(vault.name)」已锁定，请先在保险箱页面解锁")
            return
        }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: mount, isDirectory: true)
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        panel.allowsMultipleSelection = true
        panel.message = folder ? "选择保险箱内要共享的文件夹" : "选择保险箱内要共享的文件"
        panel.prompt = "共享"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        var failures: [String] = []
        for url in panel.urls {
            do {
                try ShareService.shared.addVaultLink(url, vault: vault)
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        refresh()
        if !failures.isEmpty {
            let alert = NSAlert()
            alert.messageText = "部分内容未能添加"
            alert.informativeText = failures.joined(separator: "\n")
            alert.runModal()
        }
    }

    @objc private func revealItem(_ sender: NSButton) {
        guard let id = uuid(from: sender, prefix: "share-reveal."),
              let item = service.store.items.first(where: { $0.id == id }),
              let path = service.resolvedPath(for: item) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func removeItem(_ sender: NSButton) {
        guard let id = uuid(from: sender, prefix: "share-remove."),
              let item = service.store.items.first(where: { $0.id == id }) else { return }
        // The underlying file is already gone: removing the record needs no
        // confirmation, there is nothing left to protect.
        if service.availability(for: item).missing {
            service.removeItem(id)
            refresh()
            return
        }
        let alert = NSAlert()
        alert.messageText = "从共享中移除「\(item.name)」？"
        alert.informativeText = item.mode == .copy
            ? "共享副本会被移到废纸篓，原文件不受影响。"
            : "只会停止共享这个位置，原文件不受影响。"
        alert.addButton(withTitle: "移除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        service.removeItem(id)
        refresh()
    }

    // MARK: - Helpers

    private func presentError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "无法完成操作"
        alert.informativeText = message
        alert.runModal()
    }

    private func vault(for sender: NSView, prefix: String) -> Vault? {
        guard let raw = sender.identifier?.rawValue, raw.hasPrefix(prefix),
              let id = UUID(uuidString: String(raw.dropFirst(prefix.count))) else {
            return nil
        }
        return vaultManager.vaults.first { $0.id == id }
    }

    private func uuid(from sender: NSView, prefix: String) -> UUID? {
        guard let raw = sender.identifier?.rawValue, raw.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(raw.dropFirst(prefix.count)))
    }

    private func header(_ text: String) -> NSTextField {
        let field = Theme.sectionHeader(text)
        field.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        return field
    }

    private func hint(_ text: String) -> NSTextField {
        let field = Theme.hint(text)
        field.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        return field
    }
}
