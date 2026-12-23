//
//  ShareItemAccessSheet.swift
//  jj-type
//
//  Editor for one share's optional additional access code and expiry date.
//  Plain AppKit window (same shape as the vault sheets). The code is an EXTRA
//  password on top of the global session code; the expiry applies to every
//  access path, including the owner's admin code.
//

import AppKit

@MainActor
final class ShareItemAccessSheet: NSWindowController, NSWindowDelegate {
    var onSave: ((String?, Date?) -> Void)?
    var onClose: (() -> Void)?

    private let item: ShareItem
    private let codeField = NSTextField()
    private let expiryToggle = NSButton(checkboxWithTitle: "设置有效期", target: nil, action: nil)
    private let datePicker = NSDatePicker()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let saveButton = Theme.primaryButton("保存", symbol: "checkmark")
    private let cancelButton = Theme.button("取消")
    private var didClose = false

    private static let contentWidth: CGFloat = 340

    init(item: ShareItem) {
        self.item = item
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 320),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "访问密码与有效期"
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
        window?.makeFirstResponder(codeField)
    }

    func windowWillClose(_ notification: Notification) {
        guard !didClose else { return }
        didClose = true
        onClose?()
    }

    private func buildContent() {
        let nameLabel = NSTextField(labelWithString: item.name)
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        let codeTitle = Theme.formLabel("访问密码（可选）")
        codeField.placeholderString = "留空表示不单独设置密码"
        codeField.font = Theme.mono()
        codeField.maximumNumberOfLines = 1
        codeField.placeholderAttributedString = NSAttributedString(
            string: "留空表示不单独设置密码",
            attributes: [.font: Theme.mono(), .foregroundColor: NSColor.placeholderTextColor])
        codeField.widthAnchor.constraint(equalToConstant: 230).isActive = true

        let generateButton = Theme.button("随机生成", symbol: "arrow.triangle.2.circlepath")
        generateButton.target = self
        generateButton.action = #selector(generateCode)

        let codeRow = NSStackView(views: [codeField, generateButton])
        codeRow.orientation = .horizontal
        codeRow.alignment = .centerY
        codeRow.spacing = 8
        codeRow.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        let codeHint = Theme.hint(
            "访客除了输入全局访问码，打开这项共享时还需输入该密码（4–8 位字母或数字）。"
            + "全局访问码与管理码仍然可以进入共享页面，但不会绕过此密码。")
        codeHint.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        expiryToggle.target = self
        expiryToggle.action = #selector(expiryToggled)
        expiryToggle.state = item.expiresAt != nil ? .on : .off

        datePicker.datePickerElements = [.yearMonthDay, .hourMinute]
        datePicker.datePickerStyle = .textFieldAndStepper
        datePicker.dateValue = item.expiresAt ?? Date().addingTimeInterval(7 * 24 * 3600)
        datePicker.isEnabled = item.expiresAt != nil
        datePicker.widthAnchor.constraint(equalToConstant: 210).isActive = true

        let expiryRow = NSStackView(views: [expiryToggle, datePicker])
        expiryRow.orientation = .horizontal
        expiryRow.alignment = .centerY
        expiryRow.spacing = 10
        expiryRow.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        let expiryHint = Theme.hint(
            "到期后这项共享立即对所有访问方式失效（包括全局码 / 管理码），文件不会被删除；"
            + "清除有效期或修改时间即可恢复。")
        expiryHint.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        errorLabel.font = Theme.caption()
        errorLabel.textColor = .systemRed
        errorLabel.maximumNumberOfLines = 0
        errorLabel.isHidden = true
        errorLabel.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        saveButton.keyEquivalent = "\r"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonsRow = NSStackView(views: [spacer, cancelButton, saveButton])
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = 8
        buttonsRow.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true

        codeField.stringValue = item.accessCode ?? ""

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.addArrangedSubview(nameLabel)
        stack.addArrangedSubview(codeTitle)
        stack.addArrangedSubview(codeRow)
        stack.addArrangedSubview(codeHint)
        stack.addArrangedSubview(expiryRow)
        stack.addArrangedSubview(expiryHint)
        stack.addArrangedSubview(errorLabel)
        stack.addArrangedSubview(buttonsRow)
        guard let window else { return }
        install(stack, in: window, width: Self.contentWidth)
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

    // MARK: - Actions

    @objc private func generateCode() {
        codeField.stringValue = ShareAccessCode.generate()
        errorLabel.isHidden = true
    }

    @objc private func expiryToggled() {
        datePicker.isEnabled = expiryToggle.state == .on
    }

    @objc private func saveClicked() {
        let rawCode = codeField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        if !rawCode.isEmpty {
            guard rawCode.count >= 4, rawCode.count <= 8 else {
                showError("访问密码需要 4–8 位")
                return
            }
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
            guard rawCode.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                showError("访问密码只能包含英文字母和数字")
                return
            }
        }
        var expiresAt: Date?
        if expiryToggle.state == .on {
            let date = datePicker.dateValue
            guard date > Date() else {
                showError("有效期必须晚于当前时间")
                return
            }
            expiresAt = date
        }
        errorLabel.isHidden = true
        onSave?(rawCode.isEmpty ? nil : rawCode, expiresAt)
        window?.close()
    }

    @objc private func cancelClicked() {
        window?.close()
    }

    private func showError(_ message: String) {
        errorLabel.stringValue = message
        errorLabel.isHidden = false
        window?.setContentSize(window?.contentView?.fittingSize ?? .zero)
    }
}
