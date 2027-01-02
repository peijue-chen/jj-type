//
//  NetWatchSettingsPage.swift
//  jj-type
//
//  「网络守护」settings page. Cards: status/switch, backup Wi-Fi, guard
//  Wi-Fi, detection + VPN + app, and webhook. The page is a fixed-height
//  scroll container so the settings window never grows past the screen.
//

import AppKit
import CoreLocation
import UniformTypeIdentifiers

@MainActor
/// Text-field width inside a card form column: the 300 pt every other field uses,
/// minus the 22 pt reveal button and the 6 pt gap, so a password row is exactly as
/// wide as the rows above it.
private let netWatchPasswordFieldWidth: CGFloat = 272

/// Total width of a password slot (field + gap + reveal button).
private let netWatchPasswordSlotWidth: CGFloat = 300

/// A password input that can be shown in plaintext.
///
/// A live `NSSecureTextField` cannot be un-masked (its cell exposes no `isSecure`), so
/// the slot holds a secure field and a plain twin and shows exactly one of them. The
/// text is carried across on every swap: revealing never drops what was typed, and
/// editing while revealed still lands in the value the page reads and saves.
///
/// The two halves are pinned to the SAME frame inside a fixed-width host instead of
/// sitting in an `NSStackView`: a stack view changes its own fitting width when an
/// arranged subview is hidden, and the form grid — which stretches this cell to the
/// full row width — then re-divides the slack between its columns, which moved every
/// field in that row sideways by ~146 pt on each click. Fixed geometry cannot move.
@MainActor
final class PasswordField: NSObject {
    let slot = NSView()
    let secure = NSSecureTextField()
    let plain = NSTextField()
    private let eye: NSButton
    private(set) var isRevealed = false

    /// The field on screen right now.
    var visibleField: NSTextField { isRevealed ? plain : secure }

    var stringValue: String {
        get { visibleField.stringValue }
        set {
            secure.stringValue = newValue
            plain.stringValue = newValue
        }
    }

    init(placeholder: String) {
        eye = Theme.iconButton(symbol: "eye", toolTip: "显示明文")
        super.init()
        for field in [secure, plain] {
            field.placeholderString = placeholder
            field.translatesAutoresizingMaskIntoConstraints = false
            slot.addSubview(field)
        }
        slot.translatesAutoresizingMaskIntoConstraints = false
        slot.addSubview(eye)
        NSLayoutConstraint.activate([
            // Every anchor pair here shares `slot` as the common ancestor, so all of
            // them are created AFTER the subviews were added.
            secure.widthAnchor.constraint(equalToConstant: netWatchPasswordFieldWidth),
            plain.widthAnchor.constraint(equalToConstant: netWatchPasswordFieldWidth),
            secure.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
            plain.leadingAnchor.constraint(equalTo: slot.leadingAnchor),
            slot.widthAnchor.constraint(equalToConstant: netWatchPasswordSlotWidth),
            // The secure half defines the slot height; the plain twin copies it so the
            // swap never changes the row height either.
            secure.topAnchor.constraint(equalTo: slot.topAnchor),
            secure.bottomAnchor.constraint(equalTo: slot.bottomAnchor),
            plain.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
            plain.heightAnchor.constraint(equalTo: secure.heightAnchor),
            eye.leadingAnchor.constraint(
                equalTo: slot.leadingAnchor, constant: netWatchPasswordFieldWidth + 6),
            eye.trailingAnchor.constraint(equalTo: slot.trailingAnchor),
            eye.centerYAnchor.constraint(equalTo: slot.centerYAnchor),
        ])
        plain.isHidden = true
        eye.target = self
        eye.action = #selector(toggleReveal)
    }

    func useDelegate(_ delegate: NSTextFieldDelegate) {
        secure.delegate = delegate
        plain.delegate = delegate
    }

    /// True for either half of this input — only one is ever on screen, so the page's
    /// text-change routing has to accept both.
    func owns(_ field: NSTextField?) -> Bool {
        field === secure || field === plain
    }

    @objc private func toggleReveal() {
        let value = visibleField.stringValue
        let responder = slot.window?.firstResponder
        let wasEditing = responder === secure.currentEditor() || responder === plain.currentEditor()
        isRevealed.toggle()
        secure.stringValue = value
        plain.stringValue = value
        secure.isHidden = isRevealed
        plain.isHidden = !isRevealed
        Theme.setSymbol(isRevealed ? "eye.slash" : "eye", on: eye)
        let tip = isRevealed ? "隐藏明文" : "显示明文"
        eye.toolTip = tip
        eye.setAccessibilityLabel(tip)
        // The field editor belongs to the hidden half otherwise, so the rest of the
        // typing would go nowhere.
        if wasEditing { slot.window?.makeFirstResponder(visibleField) }
    }
}

final class NetWatchSettingsPage: NSObject, NSTextFieldDelegate {
    let view: NSScrollView

    private let service: NetWatchService
    private var config: NetWatchConfig

    /// One backup Wi-Fi entry of the fallback list, holding its own fields.
    ///
    /// `passwordOwner` / `portalPasswordOwner` record which SSID the password text
    /// in that row was typed for: editing the SSID must NOT write the old network's
    /// password under the new name (that silently corrupts the other network's key).
    @MainActor
    private final class BackupRow {
        let ssid = NSTextField()
        let password = PasswordField(placeholder: "Wi-Fi 密码（保存在钥匙串）")
        let portalURL = NSTextField()
        let portalUser = NSTextField()
        let portalPassword = PasswordField(placeholder: "保存在钥匙串")
        var passwordOwner = ""
        var portalPasswordOwner = ""
        let container = NSStackView()
        /// "备用网络 1"… — the ordinal IS the fallback order, so it is re-numbered
        /// whenever the list changes rather than being a static caption.
        let title = NSTextField(labelWithString: "备用网络")
        let statusLabel = NSTextField(wrappingLabelWithString: "")
        let testButton = Theme.button("测试连接", symbol: "network")
        let upButton = Theme.button("上移", symbol: "chevron.up")
        let downButton = Theme.button("下移", symbol: "chevron.down")
        let removeButton = Theme.button("删除", symbol: "trash")
        init() {
            container.orientation = .vertical
            container.alignment = .leading
            container.spacing = 8
            container.translatesAutoresizingMaskIntoConstraints = false
            statusLabel.isHidden = true
        }

        /// True for any text field of this row, including either half of a password
        /// slot (only one of those is ever on screen).
        func owns(_ field: NSTextField) -> Bool {
            field === ssid || field === portalURL || field === portalUser
                || password.owns(field) || portalPassword.owns(field)
        }

        /// Shows a line of feedback under 「测试连接」. An EMPTY line is HIDDEN rather
        /// than left blank: a wrapping label with no text still reserves its line
        /// height, which showed up as a gap in the middle of the row.
        func setStatus(_ text: String, color: NSColor) {
            statusLabel.stringValue = text
            statusLabel.textColor = color
            statusLabel.isHidden = text.isEmpty
        }

        /// A 「测试连接」 verdict describes the configuration that produced it, so any
        /// edit to the row retires it: left in place, a green 「已连上…」 reads as
        /// still-true for a network whose SSID or password has just changed.
        func clearTestResult() {
            guard !statusLabel.isHidden else { return }
            setStatus("", color: .secondaryLabelColor)
        }
    }

    // Status
    private let enabledToggle = NSButton(checkboxWithTitle: "启用网络守护", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let checkButton = Theme.button("立即检查", symbol: "arrow.clockwise")
    private let switchButton = Theme.button("立即切换备用网络", symbol: "wifi.exclamationmark")

    // Backup Wi-Fi (ordered fallback list)
    private let backupStack = NSStackView()
    private var backupRows: [BackupRow] = []
    private let addBackupButton = Theme.button("添加备用 Wi-Fi", symbol: "plus")
    private let interfaceField = NSTextField()
    private let wifiStatusLabel = NSTextField(wrappingLabelWithString: "")
    private let wifiCheckButton = Theme.button("检测当前 Wi-Fi", symbol: "wifi")
    private let locationStatusLabel = NSTextField(wrappingLabelWithString: "")
    private let locationButton = Theme.button("允许读取 Wi-Fi 名称", symbol: "location")

    // Guard Wi-Fi (坚守 Wi-Fi)
    private let guardEnabledToggle = NSButton(checkboxWithTitle: "启用坚守 Wi-Fi", target: nil, action: nil)
    private let guardSSIDField = NSTextField()
    private let guardPassword = PasswordField(placeholder: "密码（保存在钥匙串）")
    private var guardPasswordOwnerSSID: String = ""
    private let guardDelayField = NSTextField()
    private let guardIntervalField = NSTextField()
    private let guardReturnButton = Theme.button("立即尝试切回坚守 Wi-Fi", symbol: "wifi")

    // Detection
    private let intervalField = NSTextField()
    private let outageField = NSTextField()
    private let cooldownField = NSTextField()
    private let overseasURLField = NSTextField()
    private let domesticURLField = NSTextField()
    private let wiredSuspendToggle = NSButton(checkboxWithTitle: "切换备用前停用故障有线", target: nil, action: nil)

    // VPN
    private let vpnToggle = NSButton(checkboxWithTitle: "恢复后测试 VPN", target: nil, action: nil)
    private let vpnPathField = NSTextField()
    private let vpnChooseButton = Theme.button("选择…", symbol: "folder")
    private let vpnGraceField = NSTextField()
    private let vpnTestButton = Theme.button("立即测试 VPN", symbol: "lock.shield")

    // App
    private let appToggle = NSButton(checkboxWithTitle: "恢复后打开指定 App", target: nil, action: nil)
    private let appPopup = NSPopUpButton()
    private let appChooseButton = Theme.button("选择…", symbol: "folder")

    // Webhook
    private let webhookToggle = NSButton(checkboxWithTitle: "启用 Webhook 通知", target: nil, action: nil)
    private let webhookField = NSTextField()
    private let notifySuccessToggle = NSButton(checkboxWithTitle: "成功时通知", target: nil, action: nil)
    private let notifyFailureToggle = NSButton(checkboxWithTitle: "失败时通知", target: nil, action: nil)
    private let recoveryMinField = NSTextField()
    private let heartbeatToggle = NSButton(checkboxWithTitle: "定期发送「守护进程运行中」通知", target: nil, action: nil)
    private let heartbeatIntervalField = NSTextField()
    private let webhookTestButton = Theme.button("发送测试通知", symbol: "paperplane")
    private let webhookResultLabel = NSTextField(wrappingLabelWithString: "")

    private static let contentWidth: CGFloat = 540
    private static let cardContentWidth: CGFloat = contentWidth - Theme.cardPadding * 2

    /// Number fields skipped by `controlTextDidChange` (see there).
    private var numberFields: [NSTextField] {
        [guardDelayField, guardIntervalField,
         intervalField, outageField, cooldownField, vpnGraceField,
         recoveryMinField, heartbeatIntervalField]
    }

    init(service: NetWatchService) {
        self.service = service
        self.config = service.config
        self.view = NSScrollView()
        super.init()
        build()
        refreshAll()
        NotificationCenter.default.addObserver(
            self, selector: #selector(statusChanged),
            name: .netWatchStatusChanged, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(locationAuthorizationChanged),
            name: .locationAuthorizationChanged, object: nil)
    }

    deinit {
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

        for card in [statusCard(), wifiCard(), guardCard(), detectionCard(), vpnCard(), appCard(), webhookCard()] {
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        }
    }

    private func statusCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("状态"))

        enabledToggle.target = self
        enabledToggle.action = #selector(controlChanged)
        card.content.addArrangedSubview(enabledToggle)

        statusLabel.font = Theme.bodyMedium()
        statusLabel.maximumNumberOfLines = 0
        statusLabel.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(statusLabel)

        checkButton.target = self
        checkButton.action = #selector(checkNow)
        switchButton.target = self
        switchButton.action = #selector(switchNow)
        let buttons = NSStackView(views: [checkButton, switchButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        card.content.addArrangedSubview(buttons)

        card.content.addArrangedSubview(hint("守护随 JJType 运行；建议在「通用」中开启开机自启，并配合防休眠使用。"))
        return card
    }

    private func wifiCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("备用 Wi-Fi"))

        // Fallback list: one block per network, TOP = TRIED FIRST. The order is the
        // switch order, so the rows are re-sortable rather than a bag of fields.
        backupStack.orientation = .vertical
        backupStack.alignment = .leading
        backupStack.spacing = 14
        backupStack.translatesAutoresizingMaskIntoConstraints = false
        card.content.addArrangedSubview(backupStack)

        interfaceField.placeholderString = "自动（\(NetWatchProbe.detectWiFiInterface())）"
        interfaceField.delegate = self
        pin(interfaceField)
        card.content.addArrangedSubview(formGrid([("网卡", interfaceField)]))

        wifiCheckButton.target = self
        wifiCheckButton.action = #selector(checkWiFi)
        locationButton.target = self
        locationButton.action = #selector(requestLocationAccess)
        addBackupButton.target = self
        addBackupButton.action = #selector(addBackupNetwork)
        let buttons = NSStackView(views: [wifiCheckButton, locationButton, addBackupButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        card.content.addArrangedSubview(buttons)

        wifiStatusLabel.font = Theme.caption()
        wifiStatusLabel.textColor = .secondaryLabelColor
        wifiStatusLabel.maximumNumberOfLines = 0
        wifiStatusLabel.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(wifiStatusLabel)

        locationStatusLabel.font = Theme.caption()
        locationStatusLabel.textColor = .secondaryLabelColor
        locationStatusLabel.maximumNumberOfLines = 0
        locationStatusLabel.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(locationStatusLabel)
        refreshLocationRow()

        card.content.addArrangedSubview(hint("断网达到阈值后，JJType 会先打开 Wi-Fi（若处于关闭状态），等无线电就绪再按上面的顺序逐个连接：第一个连不上、或连上却上不了网，就接着试第二个。密码只写入钥匙串，不落配置文件。macOS 14.4 起 Wi-Fi 名称属于定位数据，未授权时系统会隐藏名称，只显示「Wi-Fi」。\n\n有些网络（酒店 / 联合办公 / 深信服 AC）连上后还要在网页里填账号密码才能真正上网，这类叫「网页认证」。填了这三项，JJType 会在连上该网络后自动提交登录；登录网址填浏览器里打开的那个即可（如 http://192.168.1.1）。\n\n每行的「测试连接」会真的断开当前网络、按本行配置连上该 Wi-Fi（需要时自动完成网页认证），再按和自动切换完全一样的三层判定验证：链路通、网页认证过、并且在这个网络上能把 OpenVPN 真正打通国外；三层全过才报「可用」，只连上却出不去会明确告诉你卡在哪一层。该网络本身能直连国外时不会去动 OpenVPN；关闭「VPN 自动处理」时只验证到链路。密码框右侧的眼睛按钮可临时显示明文。\n\n「算切换成功」要三层都过：链路连上、网页认证通过、OpenVPN 也能在这个网络上起来（若已启用 VPN 自动处理）。任一层不成立就结束 OpenVPN 再试下一个备用网络，全部失败时通知会逐个写明原因，不会停在第一个只能上国内网的网络上。"))
        return card
    }

    // MARK: - Backup network rows

    /// Builds one fallback-list block. The row buttons act by index, which
    /// `retagBackupRows` keeps in sync with the array position.
    private func makeBackupRow(_ network: BackupNetwork) -> BackupRow {
        let row = BackupRow()
        row.container.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true

        row.ssid.placeholderString = "Wi-Fi 名称（SSID）"
        row.portalURL.placeholderString = "不需要可留空，如 http://192.168.1.1"
        row.portalUser.placeholderString = "留空表示不需要网页认证"
        for field in [row.ssid, row.portalURL, row.portalUser] {
            field.delegate = self
            pin(field)
        }
        row.password.useDelegate(self)
        row.portalPassword.useDelegate(self)
        row.ssid.stringValue = network.ssid
        row.password.stringValue = KeychainStore.loadWiFiPassword(ssid: network.ssid) ?? ""
        row.passwordOwner = network.ssid
        row.portalURL.stringValue = network.portalURL
        row.portalUser.stringValue = network.portalUser
        row.portalPassword.stringValue = KeychainStore.loadPortalPassword(ssid: network.ssid) ?? ""
        row.portalPasswordOwner = network.ssid

        row.testButton.target = self
        row.testButton.action = #selector(testConnect(_:))
        row.upButton.target = self
        row.upButton.action = #selector(moveBackupUp(_:))
        row.downButton.target = self
        row.downButton.action = #selector(moveBackupDown(_:))
        row.removeButton.target = self
        row.removeButton.action = #selector(removeBackupNetwork(_:))

        row.title.font = Theme.bodyMedium()
        row.title.textColor = .secondaryLabelColor
        // The label, not a spacer view, absorbs the slack: a bare NSView inside a
        // stack view has no intrinsic size and would fight the row's own width.
        row.title.setContentHuggingPriority(.init(1), for: .horizontal)
        let controls = NSStackView(views: [row.title, row.upButton, row.downButton, row.removeButton])
        controls.orientation = .horizontal
        controls.spacing = 6
        controls.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true

        row.container.addArrangedSubview(controls)
        row.container.addArrangedSubview(formGrid([
            ("名称", row.ssid),
            ("密码", row.password.slot),
            ("登录网址", row.portalURL),
            ("登录账号", row.portalUser),
            ("登录密码", row.portalPassword.slot),
        ]))

        row.statusLabel.font = Theme.caption()
        row.statusLabel.textColor = .secondaryLabelColor
        row.statusLabel.maximumNumberOfLines = 0
        row.statusLabel.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        row.container.addArrangedSubview(row.testButton)
        row.container.addArrangedSubview(row.statusLabel)
        return row
    }

    /// Recreates every row from the persisted config (runs once, after `build()`).
    private func reloadBackupRows() {
        backupRows = config.backupNetworks.map { makeBackupRow($0) }
        if backupRows.isEmpty {
            backupRows = [makeBackupRow(BackupNetwork())]
        }
        rebuildBackupStack()
    }

    private func rebuildBackupStack() {
        for subview in backupStack.arrangedSubviews {
            backupStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        for row in backupRows {
            backupStack.addArrangedSubview(row.container)
        }
        retagBackupRows()
    }

    /// The row buttons act by index, and the indexes move whenever the list does.
    private func retagBackupRows() {
        for (index, row) in backupRows.enumerated() {
            for button in [row.upButton, row.downButton, row.removeButton, row.testButton] {
                button.tag = index
            }
            row.title.stringValue = index == 0 ? "备用网络 1（优先）" : "备用网络 \(index + 1)"
            let isLast = index == backupRows.count - 1
            row.upButton.isEnabled = index > 0
            row.downButton.isEnabled = !isLast
            // The list must never end up empty through the delete button: an empty
            // fallback chain is a configuration mistake, not a choice.
            row.removeButton.isEnabled = !isLast || backupRows.count > 1
        }
    }

    @objc private func addBackupNetwork() {
        // Flush the typed values first, so the new row is appended after the list
        // the user just edited rather than after the config as it was when the page
        // opened.
        saveConfig()
        backupRows.append(makeBackupRow(BackupNetwork()))
        rebuildBackupStack()
        if let ssid = backupRows.last?.ssid {
            view.window?.makeFirstResponder(ssid)
        }
    }

    @objc private func removeBackupNetwork(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < backupRows.count, backupRows.count > 1 else { return }
        let row = backupRows.remove(at: sender.tag)
        row.container.removeFromSuperview()
        rebuildBackupStack()
        saveConfig()
    }

    @objc private func moveBackupUp(_ sender: NSButton) {
        moveBackup(from: sender.tag, to: sender.tag - 1)
    }

    @objc private func moveBackupDown(_ sender: NSButton) {
        moveBackup(from: sender.tag, to: sender.tag + 1)
    }

    private func moveBackup(from: Int, to: Int) {
        guard from >= 0, from < backupRows.count, to >= 0, to < backupRows.count else { return }
        backupRows.swapAt(from, to)
        rebuildBackupStack()
        saveConfig()
    }

    /// Reads the rows into the config shape (trimmed, empty names dropped).
    private func collectBackupNetworks() -> [BackupNetwork] {
        backupRows.map { row in
            BackupNetwork(
                ssid: row.ssid.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                portalURL: row.portalURL.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                portalUser: row.portalUser.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }.filter { !$0.ssid.isEmpty }
    }

    /// Writes each row's passwords to the Keychain, but only while the text still
    /// belongs to the SSID in that row (ownership set in `controlTextDidChange`).
    /// The owner is NEVER advanced here — that would turn every SSID keystroke into
    /// "the old password belongs to the new name".
    private func saveBackupPasswords() {
        for row in backupRows {
            let ssid = row.ssid.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ssid.isEmpty else { continue }
            if row.passwordOwner == ssid, !row.password.stringValue.isEmpty {
                KeychainStore.saveWiFiPassword(row.password.stringValue, ssid: ssid)
            }
            if row.portalPasswordOwner == ssid, !row.portalPassword.stringValue.isEmpty {
                KeychainStore.savePortalPassword(row.portalPassword.stringValue, ssid: ssid)
            }
        }
    }

    private func guardCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("坚守 Wi-Fi"))

        guardEnabledToggle.target = self
        guardEnabledToggle.action = #selector(controlChanged)
        card.content.addArrangedSubview(guardEnabledToggle)

        guardSSIDField.placeholderString = "坚守 Wi-Fi 名称（SSID）"
        guardSSIDField.delegate = self
        pin(guardSSIDField)

        guardPassword.useDelegate(self)

        configureNumberField(guardDelayField, value: config.guardCheckDelaySeconds)
        configureNumberField(guardIntervalField, value: config.guardCheckIntervalSeconds)

        card.content.addArrangedSubview(formGrid([
            ("SSID", guardSSIDField),
            ("密码", guardPassword.slot),
            ("首次回切等待（秒）", guardDelayField),
            ("回切检查间隔（秒）", guardIntervalField),
        ]))

        guardReturnButton.target = self
        guardReturnButton.action = #selector(returnToGuardNow)
        card.content.addArrangedSubview(guardReturnButton)

        card.content.addArrangedSubview(hint("勾选「启用坚守 Wi-Fi」并配置后：切换到备用 Wi-Fi 并等待「首次回切等待」后开始尝试切回坚守 Wi-Fi；失败则按「回切检查间隔」定时重试，直到切回成功。不论当时停在哪个备用网络上、也不论守护当前显示「正常」还是「失败」，回切都会按计划进行。开机后默认走有线、坚守还没关联（或 OpenVPN 还在跑）时也一样会安排一次回切（见「回切规则」③）。取消勾选会停止回切轮询并保留已填配置。"))
        card.content.addArrangedSubview(fieldExplanation("回切规则",
            "① 当前使用**有线**且**这条有线本身**国内 / 国外都能正常访问：退出 OpenVPN，把 Wi-Fi 切回坚守并测试国内外访问；成功则保留坚守并停止轮询，失败则**留在有线**（不切备用网络），必要时在这条线上重新打开 OpenVPN，等下一次检查。有线只能靠 OpenVPN 才出得去时不会去动它（退掉隧道就没有出国的路了），等下一次检查。\n"
            + "② 当前使用**Wi-Fi**：若在备用 Wi-Fi 上，先退出 OpenVPN，再切换回坚守并确认切换成功后测试国内外访问；成功则保留坚守并停止轮询，失败则按备用顺序找回一个「真能用」的备用 Wi-Fi + 重新打开 OpenVPN，等下一次定时重试；全部备用都不行时留在最后一个已连上的网络上等下次重试，不会在探测不到的链路上强开 OpenVPN。\n"
            + "③ 守护启动时机器已经在**有线**上（有线与坚守通常是同一个网络）：如果坚守 Wi-Fi 还没关联、或者 OpenVPN 还在跑，会按「首次回切等待」安排一次回切，把状态收敛成「有线出流量 + 坚守已关联 + 不跑 OpenVPN」；已经收敛好了就不再重复安排，不会每隔一段时间重连同一个 Wi-Fi。\n"
            + "「首次回切等待」只在**刚切到备用网络**时计时；网络自行恢复（断网结束、插上网线）后不再等满这个时间，恢复的那次检查就会把回切提前到下一次检查（仍会避开「切换冷却」，刚换过网络不会立刻再拆掉）。\n"
            + "坚守 Wi-Fi 不与 OpenVPN 同时使用：切回坚守一定会先退出 OpenVPN，回切过程中绝不会重新打开它。\n"
            + "切回坚守后如果这个网络「国内通、国外不通」，守护当成坚守真断了处理：按「断网判定」计时后重新走备用顺序（先在坚守上结束 OpenVPN），而不是在坚守上打开 OpenVPN 去试。"))
        return card
    }

    private func detectionCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("检测与切换"))

        wiredSuspendToggle.target = self
        wiredSuspendToggle.action = #selector(controlChanged)
        card.content.addArrangedSubview(wiredSuspendToggle)

        configureNumberField(intervalField, value: config.checkIntervalSeconds)
        configureNumberField(outageField, value: config.outageThresholdSeconds)
        configureNumberField(cooldownField, value: config.switchCooldownSeconds)
        overseasURLField.delegate = self
        pin(overseasURLField)
        domesticURLField.delegate = self
        pin(domesticURLField)

        card.content.addArrangedSubview(formGrid([
            ("检查间隔（秒）", intervalField),
            ("断网判定（秒）", outageField),
            ("切换冷却（秒）", cooldownField),
            ("国外链接", overseasURLField),
            ("国内链接", domesticURLField),
        ]))

        card.content.addArrangedSubview(fieldExplanation("检查间隔",
            "多久做一次网络探测。默认 30 秒。调小响应更快、更耗电；调大更省电但发现断网更慢。"))
        card.content.addArrangedSubview(fieldExplanation("断网判定",
            "连续多久探测失败才认为「真的断网」并开始切换备用网络。默认 600 秒（10 分钟）。设置它是为了避免路由器瞬断、DNS 抖动这类几秒的网络波动就触发切网。\n在坚守 Wi-Fi 上「国内通、国外不通」也用这个阈值计时（坚守不跑 OpenVPN，出不去就等于这个网络不能用），到点同样会切到备用网络。"))
        card.content.addArrangedSubview(fieldExplanation("切换冷却",
            "两次切换备用网络之间的最短间隔。默认 300 秒（5 分钟）。切换失败后不会立刻反复重试，避免 Wi-Fi 被反复断开重连。"))
        card.content.addArrangedSubview(fieldExplanation("三层探测",
            "① 先看物理链路（有网卡、网关能 ping 通；网关禁 ping 时用绑定该网卡的国内请求确认）。链路不通时不发任何请求，"
            + "直接走「备用网络 → OpenVPN」。\n"
            + "② 再打开**国外链接**：能打开就说明出国的路是通的，判定健康。\n"
            + "③ 国外打不开时，才进一步测**国内链接**，再按当前所在的网络分别处理：\n"
            + "   · 在**坚守 Wi-Fi** 上 —— 坚守本来就不跑 OpenVPN，所以「出不去国外」就等于这个网络真不能用：先结束 OpenVPN（清掉可能残留的半开隧道），按「断网判定」计时，到点就走「备用网络 → OpenVPN」链路，全程不会在坚守上重新打开 OpenVPN；\n"
            + "   · 在**备用 Wi-Fi** 上 —— 判定为隧道掉了，只重启 OpenVPN、不动网络；同一个网络上重启 3 次仍不通就去试其余备用网络；\n"
            + "   · 国内也不通 —— 判定断网，切备用网络。\n"
            + "④ 备用网络要**连上 + 网页认证通过 + OpenVPN 起得来**才算成功；只连上却出不去（或 VPN 起不来）就结束 OpenVPN 换下一个备用网络。同一个网络上 OpenVPN 连续重启 3 次仍不通，也会直接去试其余备用网络。\n"
            + "「通」的标准是返回 **2xx / 3xx**（200、204、301、302 都算）；403 被封锁、5xx 网关故障、连接失败或超时都算不通。\n"
            + "另外会抽查一次 Apple 的连通性页面：如果它能连上却把内容换成了登录页，判定为「需要网页登录」（酒店 / 机场 Wi-Fi），"
            + "此时不会重启 VPN、也不会切备用网络 —— 这类网络只能手动登录。"))
        card.content.addArrangedSubview(fieldExplanation("停用故障有线",
            "切换备用 Wi-Fi 前，如果默认路由停在一块**出不去的有线**上，先停用这条有线服务，让备用 Wi-Fi 接管默认路由（否则备用 Wi-Fi 连上了也上不了网）。"
            + "回切坚守前会先重新打开这条有线并做国内外访问测试：通了说明网络已恢复，继续切回坚守；不通就重新停掉、留在备用 Wi-Fi 等下一次检查。停用守护或退出时会把这条有线还原。\n"
            + "关闭此开关则退回旧行为（只连 Wi-Fi、不动有线）。此操作需要管理员权限：管理员账户直接生效，标准账户在守护启用时授权一次后台服务即可。"))
        return card
    }

    /// A form field explanation: bold label line + wrapped description.
    private func fieldExplanation(_ title: String, _ text: String) -> NSView {
        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 11, weight: .semibold)
        name.textColor = .secondaryLabelColor
        let body = NSTextField(wrappingLabelWithString: text)
        body.font = .systemFont(ofSize: 11)
        body.textColor = .tertiaryLabelColor
        body.maximumNumberOfLines = 0
        body.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        let stack = NSStackView(views: [name, body])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        return stack
    }

    private func vpnCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("VPN"))

        vpnToggle.target = self
        vpnToggle.action = #selector(controlChanged)
        card.content.addArrangedSubview(vpnToggle)

        vpnPathField.delegate = self
        pin(vpnPathField)
        vpnChooseButton.target = self
        vpnChooseButton.action = #selector(chooseVPNPath)
        let pathRow = NSStackView(views: [vpnPathField, vpnChooseButton])
        pathRow.orientation = .horizontal
        pathRow.spacing = 8

        configureNumberField(vpnGraceField, value: config.vpnGraceSeconds)

        // No "VPN 服务" field: whether the tunnel works is decided by the
        // overseas LINK, so any VPN client (or a network that is itself a VPN)
        // is handled without naming a system VPN service.
        card.content.addArrangedSubview(formGrid([
            ("App 路径", pathRow),
            ("断开阈值（秒）", vpnGraceField),
        ]))

        vpnTestButton.target = self
        vpnTestButton.action = #selector(testVPN)
        card.content.addArrangedSubview(vpnTestButton)

        card.content.addArrangedSubview(fieldExplanation("断开阈值",
            "VPN 连续断开多久才去重启它。默认 120 秒。设短了会在 VPN 自己重连的过程中被强行打断；设长了则恢复更慢。"))
        card.content.addArrangedSubview(fieldExplanation("备用网络前置",
            "重启 OpenVPN 前先确认当前是否连在**备用 Wi-Fi** 上：连的是别的 Wi-Fi（而备用 Wi-Fi 已配置）时，先切到备用网络再重启 OpenVPN —— "
            + "有些网络连 VPN 服务器本身都连不上，在原网络上重启多少次都不会成功。"
            + "有线网络或未连 Wi-Fi 时不动网络；切到备用网络后如果国外链接已可直接访问，就不再重启 VPN。"))
        card.content.addArrangedSubview(fieldExplanation("连接方式",
            "OpenVPN Connect 没有命令行「连接」指令，所以这里是先退出 App，再用完整路径重新启动，靠它开机/启动即自动连接的特性建立隧道，最多等待 60 秒。\n"
            + "打开它之前一定会先确认网络：等网卡拿到地址、并且绑定这块网卡的国内请求能通（最多等 20 秒，因为刚连上的 Wi-Fi 可能还在获取地址）。国内都不通时**不会**打开 OpenVPN——没有链路它只会白等，也会把「网络没连好」误报成「VPN 连不上」。"))
        return card
    }

    private func appCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("恢复后打开 App"))

        appToggle.target = self
        appToggle.action = #selector(controlChanged)
        card.content.addArrangedSubview(appToggle)

        appPopup.target = self
        appPopup.action = #selector(controlChanged)
        appPopup.widthAnchor.constraint(equalToConstant: 300).isActive = true
        appChooseButton.target = self
        appChooseButton.action = #selector(chooseApp)
        let row = NSStackView(views: [appPopup, appChooseButton])
        row.orientation = .horizontal
        row.spacing = 8
        card.content.addArrangedSubview(row)

        card.content.addArrangedSubview(hint("网络恢复（并完成 VPN 检查）后打开这个 App，每次恢复只执行一次。"))
        return card
    }

    private func webhookCard() -> CardView {
        let card = Theme.card()
        card.content.addArrangedSubview(header("通知"))

        webhookToggle.target = self
        webhookToggle.action = #selector(controlChanged)
        card.content.addArrangedSubview(webhookToggle)

        webhookField.placeholderString = "https://…"
        webhookField.delegate = self
        // Full width instead of a 300 pt box: webhook URLs carry a long token
        // that was being cut off in the middle, making it impossible to check
        // which channel the notification goes to. The stored value was always
        // complete — only the view was narrow.
        webhookField.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        // Horizontal scrolling keeps the caret and the END of the token reachable
        // while editing a value longer than the field.
        webhookField.cell?.isScrollable = true
        webhookField.cell?.wraps = false
        card.content.addArrangedSubview(webhookField)
        webhookField.toolTip = "完整地址会原样保存；这里显示不下时可以用方向键滚动查看"

        notifySuccessToggle.target = self
        notifySuccessToggle.action = #selector(controlChanged)
        notifyFailureToggle.target = self
        notifyFailureToggle.action = #selector(controlChanged)
        let toggles = NSStackView(views: [notifySuccessToggle, notifyFailureToggle])
        toggles.orientation = .horizontal
        toggles.spacing = 16
        card.content.addArrangedSubview(toggles)

        heartbeatToggle.target = self
        heartbeatToggle.action = #selector(controlChanged)
        card.content.addArrangedSubview(heartbeatToggle)

        configureNumberField(heartbeatIntervalField, value: config.heartbeatIntervalSeconds)
        configureNumberField(recoveryMinField, value: config.recoveryNoticeMinSeconds)
        card.content.addArrangedSubview(formGrid([
            ("心跳间隔（秒）", heartbeatIntervalField),
            ("恢复通知最小中断（秒）", recoveryMinField),
        ]))

        webhookTestButton.target = self
        webhookTestButton.action = #selector(testWebhook)
        card.content.addArrangedSubview(webhookTestButton)

        webhookResultLabel.font = Theme.caption()
        webhookResultLabel.maximumNumberOfLines = 0
        webhookResultLabel.widthAnchor.constraint(equalToConstant: Self.cardContentWidth - 2).isActive = true
        card.content.addArrangedSubview(webhookResultLabel)

        card.content.addArrangedSubview(hint("通知格式：标题 / 时间 / 主机 / 网络 / 原因 / 结果 / 详情，末尾带分隔线，方便在群里按条阅读。"
            + "「网络」是发送时实际使用的网络名：Wi-Fi 显示 SSID，有线显示系统网络服务名（如「USB 10/100/1000 LAN」）。"
            + "断网期间通知会进入本地队列，网络恢复后自动补发。"))
        card.content.addArrangedSubview(fieldExplanation("恢复通知",
            "任何一次中断结束（断链自行恢复、切到备用网络、或 VPN 自己重新连上）都会在探测到恢复的**那一次检查**里立刻发一条「网络已恢复」，"
            + "不等 VPN 重启 / App 启动完成 —— 那一步较慢，之前正是它把恢复通知拖到了网络已经可用之后。"
            + "整个网络断开（断网）无论持续多久，恢复后都会通知。"
            + "「恢复通知最小中断」只过滤 VPN / 网页登录的短抖动：中断时长小于该值时不单独通知，避免 VPN 抖动十几秒就刷一条。"))
        card.content.addArrangedSubview(fieldExplanation("心跳通知",
            "开启后，只要网络正常，每隔「心跳间隔」就发一条「守护进程仍在运行」的通知，用来确认守护没有悄悄退出。"
            + "默认 7200 秒（2 小时）。它借用正常的探测节奏，不额外开定时器，所以实际间隔可能比设定值多出一个检查间隔。"
            + "断网期间不发；恢复后仍按上次心跳的时间继续计时，间隔不会被断网或恢复推迟（因此可能紧接着恢复通知再发一条）。"
            + "Mac 休眠期间不会发；睡眠超过一个间隔醒来后，计时会从醒来的时刻重新开始，而不是醒来立刻补发一条。"))
        return card
    }

    // MARK: - Helpers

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

    private func pin(_ field: NSView, width: CGFloat = 300) {
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    private func formGrid(_ rows: [(String, NSView)]) -> NSGridView {
        let labels = rows.map { Theme.formLabel($0.0) }
        let grid = NSGridView(views: zip(labels, rows.map { $0.1 }).map { [$0.0, $0.1] })
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        // The card is wider than the form, and NSGridView hands that surplus to
        // whichever column it picks — the same page measured a 146 pt difference in
        // where the field column starts. A fixed label column means the slack can only
        // land in the field column, whose cells are leading-aligned, so every field
        // keeps one x for the life of the window.
        grid.column(at: 0).width = labels
            .map { ceil($0.fittingSize.width) }
            .max() ?? 0
        return grid
    }

    private func configureNumberField(_ field: NSTextField, value: Int) {
        let formatter = NumberFormatter()
        formatter.numberStyle = .none
        formatter.minimum = 1
        field.formatter = formatter
        field.stringValue = String(value)
        field.delegate = self
        pin(field, width: 120)
    }

    // MARK: - Refresh

    /// Called by the settings window every time this page is shown.
    ///
    /// Must NEVER overwrite the fields from `service.config` — that would throw
    /// away text the user typed but has not committed yet (a text field only
    /// reports back on Return / focus loss, so switching pages mid-edit used to
    /// wipe the half-typed SSID). The page is the single source of truth for its
    /// own fields; only the live status label and the installed-item popups are
    /// refreshed here.
    func refresh() {
        // Flush anything still being edited before the page is hidden, so a
        // pending edit is saved rather than silently dropped.
        view.window?.makeFirstResponder(nil)
        syncEnabledToggle()
        refreshStatus()
        loadAppList()
    }

    /// Called when the settings window actually SHOWS this page — but never
    /// from `refresh()`, which also runs on every 30 s status notification.
    /// Requesting location there would re-trigger (and re-log) the system
    /// prompt on every probe tick.
    func pageDidShow() {
        refreshLocationRow()
        LocationPermission.shared.request()
    }

    /// Keeps the 启用 checkbox in sync with the service.
    ///
    /// The toggle can also be flipped from the menu bar. Without this the
    /// checkbox kept its old state and the NEXT save ("var newConfig = config"
    /// plus that stale checkbox) silently switched the watchdog back on — or
    /// off — behind the user's back. Only the toggle is synced: the text fields
    /// stay owned by the page so an in-progress edit is never overwritten.
    private func syncEnabledToggle() {
        let live = service.config.enabled
        guard live != config.enabled else { return }
        config.enabled = live
        enabledToggle.state = live ? .on : .off
    }

    /// One-time population from the persisted config, run after `build()`.
    private func refreshAll() {
        config = service.config
        enabledToggle.state = config.enabled ? .on : .off
        reloadBackupRows()
        interfaceField.stringValue = config.wifiInterface
        guardEnabledToggle.state = config.guardEnabled ? .on : .off
        guardSSIDField.stringValue = config.guardSSID
        guardPassword.stringValue = KeychainStore.loadWiFiPassword(ssid: config.guardSSID) ?? ""
        guardPasswordOwnerSSID = config.guardSSID
        guardDelayField.stringValue = String(config.guardCheckDelaySeconds)
        guardIntervalField.stringValue = String(config.guardCheckIntervalSeconds)
        intervalField.stringValue = String(config.checkIntervalSeconds)
        outageField.stringValue = String(config.outageThresholdSeconds)
        cooldownField.stringValue = String(config.switchCooldownSeconds)
        overseasURLField.stringValue = config.overseasProbeURL
        domesticURLField.stringValue = config.domesticProbeURL
        wiredSuspendToggle.state = config.wiredSuspendEnabled ? .on : .off
        vpnToggle.state = config.vpnTestEnabled ? .on : .off
        vpnPathField.stringValue = config.vpnAppPath
        vpnGraceField.stringValue = String(config.vpnGraceSeconds)
        appToggle.state = config.launchAppEnabled ? .on : .off
        webhookToggle.state = config.webhookEnabled ? .on : .off
        webhookField.stringValue = config.webhookURL
        notifySuccessToggle.state = config.notifyOnSuccess ? .on : .off
        notifyFailureToggle.state = config.notifyOnFailure ? .on : .off
        recoveryMinField.stringValue = String(config.recoveryNoticeMinSeconds)
        heartbeatToggle.state = config.heartbeatEnabled ? .on : .off
        heartbeatIntervalField.stringValue = String(config.heartbeatIntervalSeconds)
        loadAppList()
        refreshStatus()
    }

    @objc private func statusChanged() {
        // A menu-bar toggle can arrive while this page is visible.
        syncEnabledToggle()
        refreshStatus()
    }

    private func refreshStatus() {
        let phase = service.phase
        statusLabel.stringValue = statusText(phase)
        statusLabel.textColor = statusColor(phase)
    }

    private func statusText(_ phase: NetWatchPhase) -> String {
        var lines = [phase.title]
        if let lastCheck = service.lastCheck {
            lines.append("上次检查：\(Self.timeFormatter.string(from: lastCheck))")
        }
        if let lastSwitch = service.lastSwitch {
            lines.append("上次切换：\(Self.timeFormatter.string(from: lastSwitch))")
        }
        if let lastRecovery = service.lastRecovery {
            lines.append("上次恢复：\(Self.timeFormatter.string(from: lastRecovery))")
        }
        if let lastHeartbeat = service.lastHeartbeatSent {
            lines.append("上次心跳：\(Self.timeFormatter.string(from: lastHeartbeat))")
        }
        if service.config.hasGuardWiFi {
            if service.isGuardChecking {
                lines.append("正在尝试切回坚守 Wi-Fi…")
            } else if let next = service.guardNextCheckAt {
                lines.append("下次尝试切回坚守 Wi-Fi：\(Self.timeFormatter.string(from: next))")
            }
        }
        if let error = service.lastError, !error.isEmpty {
            lines.append("最近错误：\(error)")
        }
        if !service.lastProbeDetail.isEmpty {
            lines.append("探测：\(service.lastProbeDetail)")
        }
        return lines.joined(separator: "\n")
    }

    private func statusColor(_ phase: NetWatchPhase) -> NSColor {
        switch phase {
        case .healthy: return .systemGreen
        case .disabled: return .secondaryLabelColor
        case .failed: return .systemRed
        default: return .systemOrange
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private func loadAppList() {
        let wanted = (appPopup.selectedItem?.representedObject as? String) ?? config.launchAppPath
        Task { [weak self] in
            let apps = await Task.detached { AppIndex.shared.apps() }.value
            guard let self else { return }
            self.appPopup.removeAllItems()
            for app in apps {
                self.appPopup.addItem(withTitle: app.name)
                self.appPopup.lastItem?.representedObject = app.url.path
            }
            // Same rule as the VPN list: keep a saved App that is no longer
            // installed (unplugged volume, moved bundle) instead of forgetting it.
            if !wanted.isEmpty, !apps.contains(where: { $0.url.path == wanted }) {
                let name = (wanted as NSString).lastPathComponent
                    .replacingOccurrences(of: ".app", with: "")
                self.appPopup.addItem(withTitle: "\(name)（未找到）")
                self.appPopup.lastItem?.representedObject = wanted
            }
            if !wanted.isEmpty {
                let index = self.appPopup.itemArray.firstIndex {
                    ($0.representedObject as? String) == wanted
                }
                if let index { self.appPopup.selectItem(at: index) }
            }
        }
    }

    // MARK: - Actions

    @objc private func controlChanged() {
        saveConfig()
    }

    /// Text fields only report on Return / focus loss, so an edit followed by
    /// closing the window or quitting the app would be lost. Free-text fields
    /// therefore save on every keystroke (idempotent and cheap — JSON into
    /// UserDefaults).
    ///
    /// Number fields are excluded on purpose: saving mid-typing would rewrite
    /// the field on a transient empty value and fight the user's cursor.
    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField,
              !numberFields.contains(where: { $0 === field }) else { return }
        if let row = backupRows.first(where: { $0.owns(field) }) {
            row.clearTestResult()
        }
        // Track which network the CURRENT password text belongs to. Without
        // this, typing an SSID fired a save while the field still held the old
        // network's password — and it was written under the half-typed name,
        // then the owner was advanced, making the corruption permanent.
        if let row = backupRows.first(where: { $0.password.owns(field) }) {
            row.passwordOwner = row.ssid.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let row = backupRows.first(where: { $0.ssid === field }) {
            row.passwordOwner = ""
        }
        if guardPassword.owns(field) {
            guardPasswordOwnerSSID = guardSSIDField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else if field === guardSSIDField {
            guardPasswordOwnerSSID = ""
        }
        if let row = backupRows.first(where: { $0.portalPassword.owns(field) }) {
            row.portalPasswordOwner = row.ssid.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let row = backupRows.first(where: { $0.ssid === field }) {
            row.portalPasswordOwner = ""
        }
        saveConfig()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        saveConfig()
    }

    /// Called by the settings window right before it closes and by the app on
    /// quit, so a value typed into a field that never resigned first responder
    /// is still persisted.
    func commitPendingEdits() {
        view.window?.makeFirstResponder(nil)
        saveConfig()
        // A verdict from a test run is feedback for the moment it happened, not a
        // state to carry into the next time the window is opened.
        backupRows.forEach { $0.clearTestResult() }
    }

    /// Persists every field. Values are coerced rather than dropped: an empty
    /// number field falls back to the previous value (never 0), and a popup with
    /// no selection keeps the stored path instead of clearing it.
    private func saveConfig() {
        var newConfig = config
        newConfig.enabled = enabledToggle.state == .on
        newConfig.backupNetworks = collectBackupNetworks()
        newConfig.wifiInterface = interfaceField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        newConfig.guardEnabled = guardEnabledToggle.state == .on
        newConfig.guardSSID = guardSSIDField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        newConfig.guardCheckDelaySeconds = positiveInt(guardDelayField, fallback: config.guardCheckDelaySeconds)
        newConfig.guardCheckIntervalSeconds = positiveInt(guardIntervalField, fallback: config.guardCheckIntervalSeconds)
        newConfig.checkIntervalSeconds = positiveInt(intervalField, fallback: config.checkIntervalSeconds)
        newConfig.outageThresholdSeconds = positiveInt(outageField, fallback: config.outageThresholdSeconds)
        newConfig.switchCooldownSeconds = positiveInt(cooldownField, fallback: config.switchCooldownSeconds)
        newConfig.overseasProbeURL = overseasURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        newConfig.domesticProbeURL = domesticURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        newConfig.wiredSuspendEnabled = wiredSuspendToggle.state == .on
        newConfig.vpnTestEnabled = vpnToggle.state == .on
        newConfig.vpnAppPath = vpnPathField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        newConfig.vpnGraceSeconds = positiveInt(vpnGraceField, fallback: config.vpnGraceSeconds)
        newConfig.launchAppEnabled = appToggle.state == .on
        // A popup whose list could not be loaded (no Apps found, or the chosen
        // App was deleted) has no selection — keep the stored path so reopening
        // the page restores it instead of forgetting the choice.
        if let path = appPopup.selectedItem?.representedObject as? String, !path.isEmpty {
            newConfig.launchAppPath = path
        }
        newConfig.webhookEnabled = webhookToggle.state == .on
        newConfig.webhookURL = webhookField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        newConfig.notifyOnSuccess = notifySuccessToggle.state == .on
        newConfig.notifyOnFailure = notifyFailureToggle.state == .on
        newConfig.recoveryNoticeMinSeconds = positiveInt(recoveryMinField, fallback: config.recoveryNoticeMinSeconds)
        newConfig.heartbeatEnabled = heartbeatToggle.state == .on
        newConfig.heartbeatIntervalSeconds = positiveInt(heartbeatIntervalField, fallback: config.heartbeatIntervalSeconds)

        // Password bookkeeping: only write the key when the password text
        // belongs to the SSID in the field (ownership set by the edit handlers
        // in controlTextDidChange). Editing the SSID invalidates it, and
        // writing an old password under a new SSID would corrupt that network.
        // The owner is NEVER advanced here — that turned every SSID keystroke
        // into "the old password belongs to the new name".
        saveBackupPasswords()
        let typedGuardPassword = guardPassword.stringValue
        if !newConfig.guardSSID.isEmpty,
           guardPasswordOwnerSSID == newConfig.guardSSID,
           !typedGuardPassword.isEmpty {
            KeychainStore.saveWiFiPassword(typedGuardPassword, ssid: newConfig.guardSSID)
        }

        config = newConfig
        service.updateConfig(newConfig)
    }

    /// A cleared or invalid number field keeps the previous value instead of
    /// collapsing to zero (which `sanitized()` would then clamp to its minimum).
    private func positiveInt(_ field: NSTextField, fallback: Int) -> Int {
        let raw = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard let value = Int(raw), value > 0 else {
            field.stringValue = String(fallback)
            return fallback
        }
        return value
    }

    @objc private func checkNow() {
        checkButton.isEnabled = false
        checkButton.title = "检查中…"
        service.checkNow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.checkButton.isEnabled = true
            self?.checkButton.title = "立即检查"
        }
    }

    @objc private func switchNow() {
        let alert = NSAlert()
        alert.messageText = "立即切换到备用网络？"
        let names = backupRows.map { $0.ssid.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        alert.informativeText = names.isEmpty
            ? "尚未配置备用 Wi-Fi，请先在「备用 Wi-Fi」中填写名称。"
            : "当前网络会被断开，并按顺序尝试：\(names.map { "「\($0)」" }.joined(separator: " → "))。"
        alert.addButton(withTitle: "切换")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        service.switchNow()
    }

    @objc private func returnToGuardNow() {
        let newGuardSSID = guardSSIDField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let backupSSIDs = collectBackupNetworks().map(\.ssid)
        guard guardEnabledToggle.state == .on else {
            let alert = NSAlert()
            alert.messageText = "请先启用坚守 Wi-Fi"
            alert.informativeText = "勾选「启用坚守 Wi-Fi」后才能尝试切回。"
            alert.runModal()
            return
        }
        guard !backupSSIDs.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "请先填写备用 Wi-Fi"
            alert.informativeText = "回切坚守 Wi-Fi 需要先配置备用 Wi-Fi，失败时才能切回备用网络。"
            alert.runModal()
            return
        }
        guard !newGuardSSID.isEmpty, !backupSSIDs.contains(newGuardSSID) else {
            let alert = NSAlert()
            alert.messageText = "请先填写坚守 Wi-Fi"
            alert.informativeText = newGuardSSID.isEmpty
                ? "需要填写坚守 Wi-Fi 的 SSID。"
                : "坚守 Wi-Fi 不能与备用 Wi-Fi 相同（它用不到 OpenVPN）。"
            alert.runModal()
            return
        }
        guard enabledToggle.state == .on else {
            let alert = NSAlert()
            alert.messageText = "请先启用网络守护"
            alert.informativeText = "启用「网络守护」后才能尝试切回坚守 Wi-Fi。"
            alert.runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = "立即尝试切回坚守 Wi-Fi？"
        alert.informativeText = "会退出 OpenVPN 并尝试连接「\(newGuardSSID)」。失败时会恢复备用 Wi-Fi 并重新打开 OpenVPN。"
        alert.addButton(withTitle: "切回")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        saveConfig()
        service.attemptGuardNow()
    }

    @objc private func checkWiFi() {
        let interface = config.wifiInterface.isEmpty
            ? NetWatchProbe.detectWiFiInterface()
            : config.wifiInterface
        wifiStatusLabel.stringValue = "检测中…"
        Task { [weak self] in
            let ssid = await Task.detached {
                NetWatchProbe.currentWiFiSSID(interface: interface)
            }.value
            guard let self else { return }
            if let ssid {
                self.wifiStatusLabel.stringValue = "当前 Wi-Fi：\(ssid)"
            } else if !LocationPermission.shared.isAuthorized {
                self.wifiStatusLabel.stringValue = "未读到 Wi-Fi 名称：可能未连接 Wi-Fi，或定位权限未授予（系统会隐藏名称；网卡 \(interface)）"
            } else {
                self.wifiStatusLabel.stringValue = "当前未连接任何 Wi-Fi（网卡 \(interface)）"
            }
        }
    }

    @objc private func requestLocationAccess() {
        if LocationPermission.shared.status == .notDetermined {
            LocationPermission.shared.request()
        } else {
            LocationPermission.shared.openSystemSettings()
        }
        refreshLocationRow()
    }

    @objc private func locationAuthorizationChanged() {
        refreshLocationRow()
    }

    /// The status row explains WHY a permission can be involved at all, since
    /// "JJType wants your location" reads as absurd for a network watchdog.
    private func refreshLocationRow() {
        switch LocationPermission.shared.status {
        case .notDetermined:
            locationStatusLabel.stringValue = "macOS 需要「定位」权限才会向 App 显示 Wi-Fi 名称。定位数据不会被读取、记录或上传。"
            locationButton.title = "允许读取 Wi-Fi 名称"
            locationButton.isEnabled = true
        case .denied, .restricted:
            locationStatusLabel.stringValue = "定位权限被拒绝：Wi-Fi 名称不可见（通知里只显示「Wi-Fi」），备用网络判断也会受限。可在 系统设置 → 隐私与安全性 → 定位服务 中重新开启。"
            locationButton.title = "打开系统设置"
            locationButton.isEnabled = true
        default:
            locationStatusLabel.stringValue = "定位权限已授予：可以读取 Wi-Fi 名称，通知会显示当前 Wi-Fi 的名称。"
            locationButton.title = "已授权"
            locationButton.isEnabled = false
        }
    }

    @objc private func chooseVPNPath() {
        chooseAppPath { [weak self] path in
            guard let self else { return }
            self.vpnPathField.stringValue = path
            self.saveConfig()
        }
    }

    @objc private func chooseApp() {
        chooseAppPath { [weak self] path in
            guard let self else { return }
            self.appPopup.addItem(withTitle: (path as NSString).lastPathComponent)
            self.appPopup.lastItem?.representedObject = path
            self.appPopup.selectItem(at: self.appPopup.numberOfItems - 1)
            self.saveConfig()
        }
    }

    private func chooseAppPath(completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        completion(url.path)
    }

    @objc private func testVPN() {
        vpnTestButton.isEnabled = false
        vpnTestButton.title = "测试中…"
        Task { [weak self] in
            let ok = await self?.service.testVPNNow() ?? false
            guard let self else { return }
            self.vpnTestButton.isEnabled = true
            self.vpnTestButton.title = "立即测试 VPN"
            let alert = NSAlert()
            alert.messageText = ok ? "VPN 已连接" : "VPN 连接失败"
            alert.informativeText = ok ? "隧道已建立。" : "请检查 VPN 服务名、App 路径与登录状态。"
            alert.runModal()
        }
    }

    /// 「测试连接」: runs the real failover path for this one row — join the network,
    /// sign in to its web portal when the probe hits one, then bring OpenVPN up on it and
    /// require the overseas link to actually open. Same three layers an automatic switch
    /// has to pass, so a row that goes green here is a backup that will really work.
    @objc private func testConnect(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < backupRows.count else { return }
        let row = backupRows[sender.tag]
        let ssid = row.ssid.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else {
            row.setStatus("请先填写该网络的 Wi-Fi 名称", color: .systemRed)
            return
        }
        let alert = NSAlert()
        alert.messageText = "测试连接「\(ssid)」？"
        alert.informativeText = "会真的断开当前网络并连上这个 Wi-Fi（需要时自动完成网页认证），再按三层判定验证能否真正上网。为保证探测的是这个网络本身，会先结束 OpenVPN 进程；链路通了之后还会在这个网络上重新打开 OpenVPN，等到出国的路真的打通才算可用（该网络本身能直连国外、或已关闭「VPN 自动处理」时不会重开）。\n\n通常 20～40 秒；需要等 OpenVPN 建立时可能到 2 分钟，连不上时会重试到约 1 分钟。若测试时同时插着网线，结果里会提示默认路由不在该网卡上（这种情况下国外那一层不能算作这个 Wi-Fi 的成绩）。\n\n测试结束后机器会留在该网络上，不会自动切回；启用「坚守 Wi-Fi」时守护会按设定时间自行尝试切回。"
        alert.addButton(withTitle: "开始测试")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // The service joins by SSID and reads both passwords from the Keychain, so the
        // row must be persisted before the test runs.
        saveConfig()
        sender.isEnabled = false
        row.setStatus("正在连接「\(ssid)」并验证链路 / 网页认证 / OpenVPN…", color: .secondaryLabelColor)
        Task { [weak self] in
            let outcome = await self?.service.testBackupNetwork(ssid: ssid)
            guard let self else { return }
            sender.isEnabled = true
            // Answer the ROW object, not `sender.tag`: 上移/下移/删除 retag the rows
            // while a test runs, so the index could name another network by now.
            guard self.backupRows.contains(where: { $0 === row }) else { return }
            // Editing the row mid-test empties the line (clearTestResult), which means
            // the verdict describes a configuration that no longer exists — drop it.
            guard !row.statusLabel.stringValue.isEmpty else { return }
            let ok = outcome?.0 ?? false
            row.setStatus(
                ok ? (outcome?.1 ?? "测试完成") : "测试失败：\(outcome?.1 ?? "守护进程未就绪")",
                color: ok ? .systemGreen : .systemRed
            )
        }
    }

    @objc private func testWebhook() {
        webhookTestButton.isEnabled = false
        webhookResultLabel.stringValue = "发送中…"
        webhookResultLabel.textColor = .secondaryLabelColor
        Task { [weak self] in
            let ok = await self?.service.sendTestWebhook() ?? false
            guard let self else { return }
            self.webhookTestButton.isEnabled = true
            self.webhookResultLabel.stringValue = ok ? "已发送，请检查频道。" : "发送失败，请检查 URL 与网络。"
            self.webhookResultLabel.textColor = ok ? .systemGreen : .systemRed
        }
    }
}
