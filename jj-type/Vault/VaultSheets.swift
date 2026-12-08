//
//  VaultSheets.swift
//  jj-type
//
//  Unlock / create dialogs, the shared lock flow (including the forced-detach
//  confirmation) and the folder-import flow. All of them are plain AppKit
//  windows/panels — the app has no storyboards and this stays consistent.
//

import AppKit

// MARK: - Unlock

@MainActor
final class VaultUnlockSheet: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?

    private let vault: Vault
    private let manager: VaultManager
    private let passwordField = NSSecureTextField()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let unlockButton = Theme.primaryButton("解锁")
    private let cancelButton = Theme.button("取消")
    private var isWorking = false
    private var failureCount = 0
    private var didClose = false

    init(vault: Vault, manager: VaultManager) {
        self.vault = vault
        self.manager = manager
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "解锁保险箱"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(passwordField)
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        onClose?()
    }

    private func buildContent() {
        let nameLabel = NSTextField(labelWithString: vault.name)
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)

        passwordField.placeholderString = "保险箱密码"
        passwordField.widthAnchor.constraint(equalToConstant: 300).isActive = true
        passwordField.target = self
        passwordField.action = #selector(unlockClicked)

        errorLabel.font = Theme.caption()
        errorLabel.textColor = .systemRed
        errorLabel.maximumNumberOfLines = 0
        errorLabel.isHidden = true
        errorLabel.widthAnchor.constraint(equalToConstant: 300).isActive = true

        statusLabel.font = Theme.caption()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isHidden = true

        unlockButton.target = self
        unlockButton.action = #selector(unlockClicked)
        unlockButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonsRow = NSStackView(views: [spacer, cancelButton, unlockButton])
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = 8
        buttonsRow.widthAnchor.constraint(equalToConstant: 300).isActive = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.addArrangedSubview(nameLabel)
        if !vault.hint.isEmpty {
            let hint = Theme.hint("提示：\(vault.hint)")
            hint.widthAnchor.constraint(equalToConstant: 300).isActive = true
            stack.addArrangedSubview(hint)
        }
        stack.addArrangedSubview(passwordField)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(errorLabel)
        stack.addArrangedSubview(buttonsRow)
        guard let window else { return }
        install(stack, in: window, width: 300)
    }

    // MARK: Actions

    @objc private func unlockClicked() {
        let passphrase = passwordField.stringValue
        guard !passphrase.isEmpty else {
            showError("请输入密码")
            return
        }
        perform { [self] in
            try await manager.unlock(vault, passphrase: passphrase)
        }
    }

    @objc private func cancelClicked() {
        window?.close()
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        setControlsEnabled(false)
        errorLabel.isHidden = true
        statusLabel.stringValue = "正在解锁…"
        statusLabel.isHidden = false
        Task { [weak self] in
            guard let self else { return }
            do {
                try await operation()
                self.finishSuccess()
            } catch {
                self.isWorking = false
                self.statusLabel.isHidden = true
                self.handle(error)
            }
        }
    }

    private func finishSuccess() {
        isWorking = false
        if let mount = manager.mountPoint(for: vault) {
            NSWorkspace.shared.open(URL(fileURLWithPath: mount, isDirectory: true))
        }
        window?.close()
    }

    private func handle(_ error: Error) {
        if case VaultError.wrongPassphrase = error {
            failureCount += 1
            showError(VaultError.wrongPassphrase.localizedDescription)
            // Throttle repeated guesses; the throttle is UX only — the image's
            // own key derivation is what actually resists offline attacks.
            let delay = min(0.5 * pow(2, Double(failureCount - 1)), 4)
            setControlsEnabled(false)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                self?.setControlsEnabled(true)
                self?.window?.makeFirstResponder(self?.passwordField)
            }
            return
        }
        setControlsEnabled(true)
        showError(error.localizedDescription)
    }

    private func showError(_ message: String) {
        errorLabel.stringValue = message
        errorLabel.isHidden = false
    }

    private func setControlsEnabled(_ enabled: Bool) {
        passwordField.isEnabled = enabled
        unlockButton.isEnabled = enabled
        cancelButton.isEnabled = enabled
    }

    private func install(_ stack: NSStackView, in window: NSWindow, width: CGFloat) {
        let container = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
            stack.widthAnchor.constraint(equalToConstant: width),
        ])
        window.contentView = container
        window.setContentSize(container.fittingSize)
    }
}

// MARK: - Create

@MainActor
final class VaultCreateSheet: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?

    private let store: SettingsStore
    private let manager: VaultManager
    private var destinationDirectory = VaultCreateSheet.defaultDirectory

    private let nameField = NSTextField()
    private let pathLabel = NSTextField(labelWithString: "")
    private let capacityField = NSTextField()
    private let passwordField = NSSecureTextField()
    private let confirmField = NSSecureTextField()
    private let hintField = NSTextField()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let createButton = Theme.primaryButton("创建", symbol: "lock.shield")
    private let cancelButton = Theme.button("取消")
    private let chooseButton = Theme.button("选择…", symbol: "folder")
    private var isWorking = false
    private var didClose = false

    /// GB bounds for the custom capacity field. The image is sparse, so a
    /// generous maximum only caps accidents, not disk usage.
    static let minCapacityGB = 0.1
    static let maxCapacityGB = 102_400.0

    static var defaultDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("JJTypeVaults", isDirectory: true)
    }

    init(store: SettingsStore, manager: VaultManager) {
        self.store = store
        self.manager = manager
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 340),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "新建保险箱"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(nameField)
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        onClose?()
    }

    private func buildContent() {
        nameField.stringValue = "保险箱"
        nameField.placeholderString = "保险箱名称"
        pin(nameField, 220)

        pathLabel.font = Theme.body()
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pin(pathLabel, 190)
        chooseButton.target = self
        chooseButton.action = #selector(chooseDirectory)
        let locationRow = NSStackView(views: [pathLabel, chooseButton])
        locationRow.spacing = 8
        updatePathLabel()

        capacityField.stringValue = "10"
        capacityField.placeholderString = "例如 10"
        capacityField.alignment = .right
        pin(capacityField, 70)
        let capacitySuffix = NSTextField(labelWithString: "GB")
        capacitySuffix.font = Theme.body()
        capacitySuffix.textColor = .secondaryLabelColor
        let capacityRow = NSStackView(views: [capacityField, capacitySuffix])
        capacityRow.spacing = 6

        passwordField.placeholderString = "至少 4 个字符"
        pin(passwordField, 220)
        confirmField.placeholderString = "再次输入密码"
        pin(confirmField, 220)
        hintField.placeholderString = "可选，解锁时显示"
        pin(hintField, 220)

        errorLabel.font = Theme.caption()
        errorLabel.textColor = .systemRed
        errorLabel.maximumNumberOfLines = 0
        errorLabel.isHidden = true

        statusLabel.font = Theme.caption()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isHidden = true

        createButton.target = self
        createButton.action = #selector(createClicked)
        createButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"

        let grid = NSGridView(views: [
            [Theme.formLabel("名称"), nameField],
            [Theme.formLabel("位置"), locationRow],
            [Theme.formLabel("容量"), capacityRow],
            [Theme.formLabel("密码"), passwordField],
            [Theme.formLabel("确认密码"), confirmField],
            [Theme.formLabel("提示"), hintField],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 12

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonsRow = NSStackView(views: [spacer, cancelButton, createButton])
        buttonsRow.spacing = 8
        buttonsRow.widthAnchor.constraint(equalToConstant: 332).isActive = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.addArrangedSubview(grid)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(errorLabel)
        stack.addArrangedSubview(buttonsRow)
        let note = Theme.hint("保险箱是一个 AES-256 加密的 APFS 磁盘映像（.sparsebundle）。密码遗失后无法恢复；解锁期间本机其他程序可以读取其中的内容。")
        note.widthAnchor.constraint(equalToConstant: 332).isActive = true
        stack.addArrangedSubview(note)
        errorLabel.widthAnchor.constraint(equalToConstant: 332).isActive = true
        guard let window else { return }
        install(stack, in: window, width: 332)
    }

    private func install(_ stack: NSStackView, in window: NSWindow, width: CGFloat) {
        let container = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
        ])
        window.contentView = container
        window.setContentSize(container.fittingSize)
    }

    private func pin(_ view: NSView, _ width: CGFloat) {
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    private func updatePathLabel() {
        pathLabel.stringValue = destinationDirectory.path
        pathLabel.toolTip = destinationDirectory.path
    }

    // MARK: Actions

    @objc private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = destinationDirectory
        panel.prompt = "选择"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        destinationDirectory = url
        updatePathLabel()
    }

    @objc private func cancelClicked() {
        window?.close()
    }

    @objc private func createClicked() {
        guard !isWorking else { return }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/"), !name.contains(":"), name.count <= 60 else {
            showError(VaultError.invalidName.localizedDescription)
            return
        }
        let password = passwordField.stringValue
        guard password.count >= 4 else {
            showError(VaultError.passwordTooShort.localizedDescription)
            return
        }
        guard password == confirmField.stringValue else {
            showError(VaultError.mismatchPasswords.localizedDescription)
            return
        }
        guard let capacityMB = Self.capacityMB(fromGBText: capacityField.stringValue) else {
            showError("容量请填写 \(Self.minCapacityGB)–\(Int(Self.maxCapacityGB)) 之间的数字，单位 GB")
            return
        }
        let hint = hintField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let directory = destinationDirectory
        let destinationPath = directory.standardizedFileURL.path
        if manager.mounted.values.contains(where: {
            destinationPath == $0 || destinationPath.hasPrefix($0 + "/")
        }) {
            showError("不能把保险箱创建在另一个保险箱内部")
            return
        }
        let imageURL = directory.appendingPathComponent(name + ".sparsebundle")
        // Refuse a name collision up front. Without this the create call throws
        // `.alreadyExists` and the catch below removes the image — deleting a
        // PRE-EXISTING vault (another record, or a backup) in the process.
        guard !FileManager.default.fileExists(atPath: imageURL.path) else {
            showError(VaultError.alreadyExists.localizedDescription)
            return
        }

        isWorking = true
        setControlsEnabled(false)
        errorLabel.isHidden = true
        statusLabel.stringValue = "正在创建并挂载…"
        statusLabel.isHidden = false

        Task { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try await Task.detached(priority: .userInitiated) {
                    try VaultService.create(imageURL: imageURL,
                                            volumeName: name,
                                            capacityMB: capacityMB,
                                            passphrase: password)
                }.value
                let vault = Vault(name: name,
                                  imagePath: imageURL.path,
                                  hint: hint,
                                  capacityMB: capacityMB)
                self.store.addVault(vault)
                do {
                    try await self.manager.unlock(vault, passphrase: password)
                } catch {
                    // The image exists and is recorded; leave it so the user can
                    // retry the unlock instead of losing the vault.
                    self.statusLabel.isHidden = true
                    self.isWorking = false
                    self.setControlsEnabled(true)
                    self.showError(error.localizedDescription)
                    return
                }
                DiagnosticLog.note("created vault \(name) at \(imageURL.path)", file: "vault.log")
                if let mount = self.manager.mountPoint(for: vault) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: mount, isDirectory: true))
                }
                self.window?.close()
            } catch {
                // The name was verified absent before hdiutil ran, so anything
                // here is a partial image from this attempt.
                try? FileManager.default.removeItem(at: imageURL)
                self.statusLabel.isHidden = true
                self.isWorking = false
                self.setControlsEnabled(true)
                self.showError(error.localizedDescription)
            }
        }
    }

    static func capacityMB(fromGBText text: String) -> Int? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard let gb = Double(raw), gb.isFinite,
              gb >= minCapacityGB, gb <= maxCapacityGB else { return nil }
        return max(1, Int((gb * 1024).rounded()))
    }

    private func showError(_ message: String) {
        errorLabel.stringValue = message
        errorLabel.isHidden = false
    }

    private func setControlsEnabled(_ enabled: Bool) {
        nameField.isEnabled = enabled
        chooseButton.isEnabled = enabled
        capacityField.isEnabled = enabled
        passwordField.isEnabled = enabled
        confirmField.isEnabled = enabled
        hintField.isEnabled = enabled
        createButton.isEnabled = enabled
        cancelButton.isEnabled = enabled
    }
}

// MARK: - Edit

/// Edits name / hint / capacity / passphrase. Everything here needs the CURRENT
/// passphrase: the sheet briefly attaches the image to verify it (and to rename
/// the volume label), capacity grows via `hdiutil resize`, and a passphrase
/// change RECREATES the image (chpass does not work on APFS images).
@MainActor
final class VaultEditSheet: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?

    private let store: SettingsStore
    private let manager: VaultManager
    private let vault: Vault

    private let nameField = NSTextField()
    private let hintField = NSTextField()
    private let capacityField = NSTextField()
    private let currentPasswordField = NSSecureTextField()
    private let newPasswordField = NSSecureTextField()
    private let confirmNewField = NSSecureTextField()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let saveButton = Theme.primaryButton("保存", symbol: "checkmark")
    private let cancelButton = Theme.button("取消")
    private var isWorking = false
    private var didClose = false

    init(vault: Vault, store: SettingsStore, manager: VaultManager) {
        self.vault = vault
        self.store = store
        self.manager = manager
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 400),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "编辑保险箱"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(nameField)
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        onClose?()
    }

    private func buildContent() {
        nameField.stringValue = vault.name
        pin(nameField, 240)

        hintField.stringValue = vault.hint
        hintField.placeholderString = "可选，解锁时显示"
        pin(hintField, 240)

        capacityField.stringValue = ""
        capacityField.placeholderString = vault.capacityText ?? "例如 10"
        capacityField.alignment = .right
        pin(capacityField, 70)
        let capacitySuffix = NSTextField(labelWithString: "GB")
        capacitySuffix.font = Theme.body()
        capacitySuffix.textColor = .secondaryLabelColor
        let capacityRow = NSStackView(views: [capacityField, capacitySuffix])
        capacityRow.spacing = 6

        currentPasswordField.placeholderString = "当前密码（必填）"
        pin(currentPasswordField, 240)
        newPasswordField.placeholderString = "留空表示不修改"
        pin(newPasswordField, 240)
        confirmNewField.placeholderString = "再次输入新密码"
        pin(confirmNewField, 240)

        errorLabel.font = Theme.caption()
        errorLabel.textColor = .systemRed
        errorLabel.maximumNumberOfLines = 0
        errorLabel.isHidden = true

        statusLabel.font = Theme.caption()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isHidden = true

        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        saveButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"

        let grid = NSGridView(views: [
            [Theme.formLabel("名称"), nameField],
            [Theme.formLabel("容量"), capacityRow],
            [Theme.formLabel("提示"), hintField],
            [Theme.formLabel("当前密码"), currentPasswordField],
            [Theme.formLabel("新密码"), newPasswordField],
            [Theme.formLabel("确认新密码"), confirmNewField],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 12

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonsRow = NSStackView(views: [spacer, cancelButton, saveButton])
        buttonsRow.spacing = 8
        buttonsRow.widthAnchor.constraint(equalToConstant: 332).isActive = true

        let note = Theme.hint("编辑时会短暂挂载保险箱校验当前密码。容量只能增大，不能缩小；修改密码会重建加密映像并把旧映像移到废纸篓（复制较慢，请耐心等待）。")
        note.widthAnchor.constraint(equalToConstant: 332).isActive = true
        errorLabel.widthAnchor.constraint(equalToConstant: 332).isActive = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.addArrangedSubview(grid)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(errorLabel)
        stack.addArrangedSubview(buttonsRow)
        stack.addArrangedSubview(note)
        guard let window else { return }
        install(stack, in: window, width: 332)
    }

    private func install(_ stack: NSStackView, in window: NSWindow, width: CGFloat) {
        let container = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20),
        ])
        window.contentView = container
        window.setContentSize(container.fittingSize)
    }

    private func pin(_ view: NSView, _ width: CGFloat) {
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    // MARK: Actions

    @objc private func cancelClicked() {
        window?.close()
    }

    @objc private func saveClicked() {
        guard !isWorking else { return }
        let newName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, !newName.contains("/"), !newName.contains(":"), newName.count <= 60 else {
            showError(VaultError.invalidName.localizedDescription)
            return
        }
        let currentPassphrase = currentPasswordField.stringValue
        guard !currentPassphrase.isEmpty else {
            showError("请输入当前密码")
            return
        }
        let newPassphrase = newPasswordField.stringValue
        if !newPassphrase.isEmpty {
            guard newPassphrase.count >= 4 else {
                showError(VaultError.passwordTooShort.localizedDescription)
                return
            }
            guard newPassphrase == confirmNewField.stringValue else {
                showError(VaultError.mismatchPasswords.localizedDescription)
                return
            }
        }
        let capacityText = capacityField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedMB: Int?
        if capacityText.isEmpty {
            requestedMB = nil
        } else if let mb = VaultCreateSheet.capacityMB(fromGBText: capacityText) {
            requestedMB = mb
        } else {
            showError("容量请填写 \(VaultCreateSheet.minCapacityGB)–\(Int(VaultCreateSheet.maxCapacityGB)) 之间的数字，单位 GB")
            return
        }
        guard !manager.isMounted(vault) else {
            showError("请先锁定保险箱再编辑")
            return
        }

        let hint = hintField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = vault
        let nameChanged = newName != target.name
        let destinationURL = target.imageURL.deletingLastPathComponent()
            .appendingPathComponent(newName + ".sparsebundle")
        // Check the new name BEFORE attaching: the volume label is renamed
        // during the verification attach, which would otherwise persist even
        // though the image itself never moves.
        if nameChanged, FileManager.default.fileExists(atPath: destinationURL.path) {
            showError(VaultError.alreadyExists.localizedDescription)
            return
        }

        isWorking = true
        setControlsEnabled(false)
        errorLabel.isHidden = true
        statusLabel.stringValue = "正在校验密码…"
        statusLabel.isHidden = false
        manager.beginEdit(target.id)

        Task { [weak self] in
            guard let self else { return }
            var workingURL = target.imageURL
            do {
                let measuredMB = try await Task.detached(priority: .userInitiated) { () -> Int in
                    let mount = try VaultService.attach(imageURL: target.imageURL,
                                                        passphrase: currentPassphrase)
                    let capacity = VaultService.volumeCapacityMB(mountPoint: mount) ?? 0
                    if nameChanged {
                        _ = VaultService.renameVolume(mountPoint: mount, to: newName)
                    }
                    try VaultService.detach(mountPoint: mount, force: false)
                    return capacity
                }.value

                if nameChanged {
                    guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
                        throw VaultError.alreadyExists
                    }
                    self.statusLabel.stringValue = "正在重命名…"
                    try await Task.detached(priority: .userInitiated) {
                        try VaultService.moveImage(from: target.imageURL, to: destinationURL)
                    }.value
                    workingURL = destinationURL
                    var renamed = target
                    renamed.name = newName
                    renamed.imagePath = destinationURL.path
                    self.store.updateVault(renamed)
                }

                let measuredCapacity = measuredMB > 0 ? measuredMB : (target.capacityMB ?? 10240)
                if let requestedMB, requestedMB + 16 < measuredCapacity {
                    throw VaultError.copyFailed("容量只能增大，不能缩小")
                }

                var finalCapacity = measuredCapacity
                if !newPassphrase.isEmpty {
                    self.statusLabel.stringValue = "正在重建加密映像（复制数据可能需要一些时间）…"
                    let used = try await Task.detached(priority: .userInitiated) {
                        try VaultService.changePassphrase(imageURL: workingURL,
                                                          volumeName: newName,
                                                          oldPassphrase: currentPassphrase,
                                                          newPassphrase: newPassphrase,
                                                          requestedCapacityMB: requestedMB)
                    }.value
                    finalCapacity = max(used, requestedMB ?? used)
                } else if let requestedMB, requestedMB > measuredCapacity {
                    self.statusLabel.stringValue = "正在扩容…"
                    try await Task.detached(priority: .userInitiated) {
                        try VaultService.resize(imageURL: workingURL,
                                                capacityMB: requestedMB,
                                                passphrase: currentPassphrase)
                    }.value
                    finalCapacity = requestedMB
                }

                var updated = self.store.vaults.first { $0.id == target.id } ?? target
                updated.name = newName
                updated.imagePath = workingURL.path
                updated.hint = hint
                if finalCapacity > 0 {
                    updated.capacityMB = finalCapacity
                }
                self.store.updateVault(updated)
                self.manager.endEdit(target.id)
                DiagnosticLog.note("edited vault \(target.name): name=\(newName) "
                                   + "capacity=\(finalCapacity)MB passwordChanged=\(!newPassphrase.isEmpty)",
                                   file: "vault.log")
                self.window?.close()
            } catch {
                self.manager.endEdit(target.id)
                self.statusLabel.isHidden = true
                self.isWorking = false
                self.setControlsEnabled(true)
                self.showError(error.localizedDescription)
            }
        }
    }

    private func showError(_ message: String) {
        errorLabel.stringValue = message
        errorLabel.isHidden = false
    }

    private func setControlsEnabled(_ enabled: Bool) {
        nameField.isEnabled = enabled
        hintField.isEnabled = enabled
        capacityField.isEnabled = enabled
        currentPasswordField.isEnabled = enabled
        newPasswordField.isEnabled = enabled
        confirmNewField.isEnabled = enabled
        saveButton.isEnabled = enabled
        cancelButton.isEnabled = enabled
    }
}

// MARK: - Shared lock flow

@MainActor
enum VaultActions {
    /// Locks a vault; a busy volume asks before a FORCE detach (which can lose
    /// unsaved work in whatever app still holds it open).
    static func lock(_ vault: Vault, manager: VaultManager) {
        Task {
            do {
                try await manager.lock(vault)
            } catch VaultError.busy {
                let alert = NSAlert()
                alert.messageText = "无法锁定「\(vault.name)」"
                alert.informativeText = "保险箱正在被其他程序使用。强制卸载可能丢失未保存的数据。"
                alert.addButton(withTitle: "强制卸载")
                alert.addButton(withTitle: "取消")
                if alert.runModal() == .alertFirstButtonReturn {
                    do {
                        try await manager.lock(vault, force: true)
                    } catch {
                        // A silently swallowed force-failure leaves the vault
                        // mounted while the menu already looks "locked".
                        let failure = NSAlert()
                        failure.messageText = "强制卸载失败"
                        failure.informativeText = error.localizedDescription
                        failure.runModal()
                    }
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "锁定失败"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
}

// MARK: - Folder import

@MainActor
enum VaultImportFlow {
    /// Pick a folder, copy it into the mounted vault, verify, then offer to
    /// move the original to the Trash (reversible).
    static func run(vault: Vault, manager: VaultManager) {
        guard let mountPoint = manager.mountPoint(for: vault) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择要加密存入「\(vault.name)」的文件夹"
        panel.prompt = "导入"
        guard panel.runModal() == .OK, let source = panel.url else { return }

        let sourcePath = source.standardizedFileURL.path
        if manager.mounted.values.contains(where: {
            sourcePath == $0 || sourcePath.hasPrefix($0 + "/")
        }) {
            let alert = NSAlert()
            alert.messageText = "无法导入"
            alert.informativeText = "所选文件夹位于某个保险箱内部，不能再次导入。"
            alert.runModal()
            return
        }

        CaptureToast.shared.show("正在导入「\(source.lastPathComponent)」…", symbol: "lock.shield")
        Task {
            do {
                let summary = try await Task.detached(priority: .userInitiated) {
                    try VaultService.importFolder(source, into: mountPoint)
                }.value
                DiagnosticLog.note("imported \(source.lastPathComponent) into \(vault.name): "
                                   + "\(summary.fileCount) files", file: "vault.log")
                CaptureToast.shared.show("已导入「\(source.lastPathComponent)」", symbol: "checkmark")

                let size = ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file)
                let alert = NSAlert()
                alert.messageText = "已导入「\(source.lastPathComponent)」"
                alert.informativeText = "共 \(summary.fileCount) 个文件，\(size)。\n是否把原文件夹移到废纸篓？"
                alert.addButton(withTitle: "移到废纸篓")
                alert.addButton(withTitle: "保留原文件夹")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                do {
                    try FileManager.default.trashItem(at: source, resultingItemURL: nil)
                } catch {
                    let failure = NSAlert()
                    failure.messageText = "移到废纸篓失败"
                    failure.informativeText = error.localizedDescription
                    failure.runModal()
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "导入失败"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }
}
