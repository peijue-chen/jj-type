//
//  APIAuthWindowController.swift
//  jj-type
//
//  鉴权配置文件 manager (feature B-1 UI): a sheet over the API window with a
//  profile list on the left and a type-aware editor on the right. Metadata
//  (name / type / key name / basic username / custom-header names) is edited
//  freely; SECRET fields go through `APIAuthSecretField` (a live secure field
//  plus a plain twin — a running NSSecureTextField cannot be un-masked, the same
//  twin trick NetWatch's PasswordField uses) and reach the Keychain only when the
//  profile is committed, never per keystroke. All UI is built on Theme.
//

import AppKit

/// A secret input: an NSSecureTextField and a plain NSTextField pinned to the
/// SAME frame, exactly one visible. The getter reads whichever is showing; the
/// setter writes BOTH, so revealing never drops a typed value and editing while
/// revealed still lands in the secret.
final class APIAuthSecretField: NSView, NSTextFieldDelegate {
    var onChange: ((String) -> Void)?

    private let secureField = NSSecureTextField()
    private let plainField = NSTextField()
    private let eyeButton = NSButton()
    private var revealed = false

    var stringValue: String {
        get { revealed ? plainField.stringValue : secureField.stringValue }
        set {
            secureField.stringValue = newValue
            plainField.stringValue = newValue
        }
    }

    var placeholder: String {
        get { secureField.placeholderString ?? "" }
        set {
            secureField.placeholderString = newValue
            plainField.placeholderString = newValue
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        for field in [secureField, plainField] as [NSTextField] {
            field.font = Theme.mono()
            field.bezelStyle = .roundedBezel
            field.controlSize = .small
            field.delegate = self
            field.translatesAutoresizingMaskIntoConstraints = false
            field.setContentHuggingPriority(.init(1), for: .horizontal)
            field.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            addSubview(field)
        }
        plainField.isHidden = true

        eyeButton.isBordered = false
        eyeButton.imagePosition = .imageOnly
        eyeButton.contentTintColor = .secondaryLabelColor
        eyeButton.target = self
        eyeButton.action = #selector(toggleReveal)
        eyeButton.toolTip = "显示 / 隐藏密钥"
        eyeButton.translatesAutoresizingMaskIntoConstraints = false
        Theme.setSymbol("eye", on: eyeButton)

        // Both fields occupy the identical slot (the plain twin overlaps the
        // secure field), so toggling visibility never reflows the row.
        NSLayoutConstraint.activate([
            eyeButton.widthAnchor.constraint(equalToConstant: 20),
            eyeButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            eyeButton.centerYAnchor.constraint(equalTo: centerYAnchor),

            secureField.leadingAnchor.constraint(equalTo: leadingAnchor),
            secureField.trailingAnchor.constraint(equalTo: eyeButton.leadingAnchor, constant: -4),
            secureField.topAnchor.constraint(equalTo: topAnchor),
            secureField.bottomAnchor.constraint(equalTo: bottomAnchor),

            plainField.leadingAnchor.constraint(equalTo: secureField.leadingAnchor),
            plainField.trailingAnchor.constraint(equalTo: secureField.trailingAnchor),
            plainField.topAnchor.constraint(equalTo: secureField.topAnchor),
            plainField.bottomAnchor.constraint(equalTo: secureField.bottomAnchor),

            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func controlTextDidChange(_ notification: Notification) {
        onChange?(stringValue)
    }

    @objc private func toggleReveal() {
        revealed.toggle()
        let current = secureField.isHidden ? plainField.stringValue : secureField.stringValue
        secureField.stringValue = current
        plainField.stringValue = current
        plainField.isHidden = !revealed
        secureField.isHidden = revealed
        Theme.setSymbol(revealed ? "eye.slash" : "eye", on: eyeButton)
        window?.makeFirstResponder(revealed ? plainField : secureField)
    }
}

final class APIAuthWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    /// Fired after any save/delete so the owner refreshes its profile popup.
    var onChanged: (() -> Void)?

    private let store = APIAuthStore()
    private var profiles: [APIAuthProfileMetadata] = []
    private var selectedID: UUID?

    /// In-memory working copy of the selected profile (secrets included); what the
    /// editor mutates and what `commitEditing()` persists.
    private var editing: APIAuthProfile?

    private let listTable = NSTableView()
    private let editorStack = NSStackView()
    private let editorScroll = NSScrollView()
    private let emptyEditorHint = NSTextField(wrappingLabelWithString: "选择左侧配置文件，或点「新建」。")
    /// Strong owners for the per-field delegate sinks — NSTextField.delegate is a
    /// WEAK reference, so without this list a sink would deallocate immediately
    /// and the field would stop reporting edits.
    private var retainedDelegates: [EditorSink] = []

    // MARK: - Presentation

    static func present(over parent: NSWindow?, onChanged: (() -> Void)?) {
        guard let parent else { return }
        let controller = APIAuthWindowController()
        controller.onChanged = onChanged
        controller.reloadProfiles()
        guard let sheet = controller.window else { return }
        parent.beginSheet(sheet) { _ in
            controller.commitEditing()
            controller.onChanged?()
        }
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 480),
                              styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.title = "鉴权配置文件"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Layout

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let header = NSTextField(labelWithString: "为请求复用一套鉴权，密钥只保存在钥匙串")
        header.font = Theme.caption()
        header.textColor = .secondaryLabelColor
        header.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(header)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("profile"))
        column.title = "配置文件"
        listTable.addTableColumn(column)
        listTable.headerView = nil
        listTable.usesAlternatingRowBackgroundColors = true
        listTable.dataSource = self
        listTable.delegate = self
        listTable.allowsEmptySelection = true
        listTable.translatesAutoresizingMaskIntoConstraints = false

        let listScroll = NSScrollView()
        listScroll.documentView = listTable
        listScroll.hasVerticalScroller = true
        listScroll.borderType = .noBorder
        listScroll.drawsBackground = false
        listScroll.wantsLayer = true
        listScroll.layer?.cornerRadius = 6
        listScroll.layer?.borderWidth = 1
        listScroll.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
        listScroll.translatesAutoresizingMaskIntoConstraints = false

        let newButton = Theme.button("新建", symbol: "plus")
        newButton.target = self
        newButton.action = #selector(newProfileClicked)
        let deleteButton = Theme.button("删除", symbol: "trash")
        deleteButton.target = self
        deleteButton.action = #selector(deleteProfileClicked)
        let listButtons = NSStackView(views: [newButton, listSpacer(), deleteButton])
        listButtons.orientation = .horizontal
        listButtons.spacing = 8

        let listPane = NSStackView(views: [listScroll, listButtons])
        listPane.orientation = .vertical
        listPane.spacing = 8
        listPane.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(listPane)

        editorStack.orientation = .vertical
        editorStack.alignment = .leading
        editorStack.spacing = 10
        editorStack.translatesAutoresizingMaskIntoConstraints = false
        editorScroll.documentView = editorStack
        editorScroll.hasVerticalScroller = true
        editorScroll.borderType = .noBorder
        editorScroll.drawsBackground = false
        editorScroll.translatesAutoresizingMaskIntoConstraints = false

        emptyEditorHint.font = Theme.body()
        emptyEditorHint.textColor = .secondaryLabelColor
        emptyEditorHint.translatesAutoresizingMaskIntoConstraints = false

        let saveButton = Theme.button("保存", symbol: "square.and.arrow.down")
        saveButton.target = self
        saveButton.action = #selector(saveClicked)
        saveButton.toolTip = "保存当前配置文件（密钥写入钥匙串）"
        let doneButton = Theme.primaryButton("完成", symbol: "checkmark")
        doneButton.target = self
        doneButton.action = #selector(doneClicked)
        let actionRow = NSStackView(views: [listSpacer(), saveButton, doneButton])
        actionRow.orientation = .horizontal
        actionRow.spacing = 10

        let editorCard = Theme.card()
        let cardBox = NSStackView(views: [editorScroll, emptyEditorHint])
        cardBox.orientation = .vertical
        cardBox.alignment = .leading
        cardBox.translatesAutoresizingMaskIntoConstraints = false
        editorCard.content.addArrangedSubview(cardBox)

        let rightPane = NSStackView(views: [editorCard, actionRow])
        rightPane.orientation = .vertical
        rightPane.spacing = 10
        rightPane.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(rightPane)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),

            listPane.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            listPane.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            listPane.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            listPane.widthAnchor.constraint(equalToConstant: 220),

            rightPane.leadingAnchor.constraint(equalTo: listPane.trailingAnchor, constant: 16),
            rightPane.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            rightPane.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            rightPane.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),

            editorStack.widthAnchor.constraint(equalTo: editorScroll.contentView.widthAnchor),
            editorScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 320),
        ])
        rebuildEditor()
    }

    private func listSpacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.init(1), for: .horizontal)
        view.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return view
    }

    // MARK: - Data

    private func reloadProfiles() {
        profiles = store.loadMetadata()
        if let id = selectedID, !profiles.contains(where: { $0.id == id }) {
            selectedID = nil
        }
        listTable.reloadData()
        if let id = selectedID, let row = profiles.firstIndex(where: { $0.id == id }) {
            listTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        loadEditor(for: selectedID)
    }

    private func loadEditor(for id: UUID?) {
        guard let id, let profile = store.fullProfile(id: id) else {
            editing = nil
            rebuildEditor()
            return
        }
        editing = profile
        rebuildEditor()
    }

    /// Persists the in-memory editor into metadata + Keychain. No-op when nothing
    /// is open.
    func commitEditing() {
        guard let profile = editing else { return }
        store.save(profile)
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile.metadata
        } else {
            profiles.append(profile.metadata)
        }
        listTable.reloadData()
    }

    // MARK: - Editor rebuild

    private func rebuildEditor() {
        retainedDelegates.removeAll()
        for view in editorStack.arrangedSubviews {
            editorStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        guard let editing else {
            editorScroll.isHidden = true
            emptyEditorHint.isHidden = false
            return
        }
        editorScroll.isHidden = false
        emptyEditorHint.isHidden = true

        let meta = editing.metadata
        editorStack.addArrangedSubview(formRow("名称", control: nameField(meta.name)))

        let typePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        typePopup.addItems(withTitles: APIAuthType.allCases.map(\.displayName))
        if let index = APIAuthType.allCases.firstIndex(of: meta.type) {
            typePopup.selectItem(at: index)
        }
        typePopup.target = self
        typePopup.action = #selector(typeChanged(_:))
        editorStack.addArrangedSubview(formRow("类型", control: typePopup))

        editorStack.addArrangedSubview(Theme.separator())

        switch meta.type {
        case .none:
            editorStack.addArrangedSubview(Theme.hint("该配置文件不注入任何鉴权信息。"))
        case .bearer:
            editorStack.addArrangedSubview(formRow("令牌", control: tokenField(editing.bearerToken)))
            editorStack.addArrangedSubview(Theme.hint("发送请求头 Authorization: Bearer <令牌>。"))
        case .basic:
            editorStack.addArrangedSubview(formRow("用户名", control: userField(meta.username)))
            editorStack.addArrangedSubview(formRow("密码", control: passwordField(editing.basicPassword)))
            editorStack.addArrangedSubview(Theme.hint("发送 Authorization: Basic base64(用户名:密码)。"))
        case .apiKey:
            editorStack.addArrangedSubview(formRow("键名", control: apiKeyNameField(meta.apiKeyName)))
            editorStack.addArrangedSubview(formRow("位置", control: locationPopup(meta.apiKeyLocation)))
            editorStack.addArrangedSubview(formRow("值", control: apiKeyValueField(editing.apiKeyValue)))
            editorStack.addArrangedSubview(Theme.hint("键名是自定义请求头名或查询参数名，例如 X-Api-Key。"))
        case .customHeaders:
            editorStack.addArrangedSubview(Theme.sectionHeader("请求头"))
            let headers = meta.customHeaders
            if headers.isEmpty {
                editorStack.addArrangedSubview(Theme.hint("暂无请求头，点「添加请求头」。"))
            }
            for header in headers {
                editorStack.addArrangedSubview(customHeaderRow(header))
            }
            let addButton = Theme.button("添加请求头", symbol: "plus")
            addButton.target = self
            addButton.action = #selector(addCustomHeaderClicked)
            let addRow = NSStackView(views: [addButton, listSpacer()])
            addRow.orientation = .horizontal
            editorStack.addArrangedSubview(addRow)
        }
    }

    /// A labeled form row: right-aligned caption + the control filling the rest.
    private func formRow(_ label: String, control: NSView) -> NSView {
        control.translatesAutoresizingMaskIntoConstraints = false
        let caption = Theme.formLabel(label)
        caption.widthAnchor.constraint(equalToConstant: 56).isActive = true
        let row = NSStackView(views: [caption, control, listSpacer()])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func editableField(_ value: String, placeholder: String,
                               commit: @escaping (String) -> Void) -> NSTextField {
        let field = NSTextField(string: value)
        field.placeholderString = placeholder
        field.font = Theme.body()
        let sink = EditorSink(commit: commit)
        retainedDelegates.append(sink)
        field.delegate = sink
        return field
    }

    private func nameField(_ value: String) -> NSTextField {
        editableField(value, placeholder: "配置文件名称，例如 生产环境") { [weak self] text in
            self?.editing?.metadata.name = text
            self?.markNameEdited(text)
        }
    }

    private func userField(_ value: String) -> NSTextField {
        editableField(value, placeholder: "用户名") { [weak self] text in
            self?.editing?.metadata.username = text
        }
    }

    private func apiKeyNameField(_ value: String) -> NSTextField {
        editableField(value, placeholder: "X-Api-Key") { [weak self] text in
            self?.editing?.metadata.apiKeyName = text
        }
    }

    private func tokenField(_ value: String) -> APIAuthSecretField {
        let field = APIAuthSecretField()
        field.stringValue = value
        field.placeholder = "Bearer 令牌"
        field.onChange = { [weak self] text in self?.editing?.bearerToken = text }
        return field
    }

    private func passwordField(_ value: String) -> APIAuthSecretField {
        let field = APIAuthSecretField()
        field.stringValue = value
        field.placeholder = "密码"
        field.onChange = { [weak self] text in self?.editing?.basicPassword = text }
        return field
    }

    private func apiKeyValueField(_ value: String) -> APIAuthSecretField {
        let field = APIAuthSecretField()
        field.stringValue = value
        field.placeholder = "密钥值"
        field.onChange = { [weak self] text in self?.editing?.apiKeyValue = text }
        return field
    }

    private func locationPopup(_ location: APIKeyLocation) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: APIKeyLocation.allCases.map(\.displayName))
        popup.selectItem(at: APIKeyLocation.allCases.firstIndex(of: location) ?? 0)
        popup.target = self
        popup.action = #selector(locationChanged(_:))
        return popup
    }

    private func customHeaderRow(_ header: APIAuthHeaderMeta) -> NSView {
        guard let editing else { return NSView() }
        let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(customHeaderToggle(_:)))
        check.state = header.enabled ? .on : .off
        check.identifier = NSUserInterfaceItemIdentifier(header.id.uuidString)
        check.toolTip = "启用 / 停用此请求头"

        let key = editableField(header.key, placeholder: "Header") { [weak self] text in
            self?.updateCustomHeader(id: header.id) { $0.key = text }
        }
        key.font = Theme.mono()
        key.controlSize = .small
        key.widthAnchor.constraint(equalToConstant: 150).isActive = true

        let value = APIAuthSecretField()
        value.stringValue = editing.customValues[header.id] ?? ""
        value.placeholder = "值（密钥）"
        value.onChange = { [weak self] text in self?.editing?.customValues[header.id] = text }

        let remove = NSButton(title: "", target: self, action: #selector(customHeaderRemove(_:)))
        remove.isBordered = false
        remove.imagePosition = .imageOnly
        remove.contentTintColor = .tertiaryLabelColor
        remove.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "删除")
        remove.identifier = NSUserInterfaceItemIdentifier(header.id.uuidString)
        remove.toolTip = "删除此请求头"
        remove.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            remove.widthAnchor.constraint(equalToConstant: 18),
            remove.heightAnchor.constraint(equalToConstant: 18),
        ])

        let row = NSStackView(views: [check, key, value, remove])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        value.setContentHuggingPriority(.init(1), for: .horizontal)
        return row
    }

    private func updateCustomHeader(id: UUID, _ mutate: (inout APIAuthHeaderMeta) -> Void) {
        guard var headers = editing?.metadata.customHeaders,
              let index = headers.firstIndex(where: { $0.id == id }) else { return }
        mutate(&headers[index])
        editing?.metadata.customHeaders = headers
    }

    private func markNameEdited(_ text: String) {
        // Repaint the list row live; the actual (Keychain-touching) write is on commit.
        if let id = selectedID, let index = profiles.firstIndex(where: { $0.id == id }) {
            profiles[index].name = text
            listTable.reloadData(forRowIndexes: IndexSet(integer: index),
                                 columnIndexes: IndexSet(integer: 0))
        }
    }

    // MARK: - Actions

    @objc private func typeChanged(_ sender: NSPopUpButton) {
        guard editing != nil,
              let type = APIAuthType.allCases[safe: sender.indexOfSelectedItem] else { return }
        editing?.metadata.type = type
        rebuildEditor()
    }

    @objc private func locationChanged(_ sender: NSPopUpButton) {
        guard let location = APIKeyLocation.allCases[safe: sender.indexOfSelectedItem] else { return }
        editing?.metadata.apiKeyLocation = location
    }

    @objc private func addCustomHeaderClicked() {
        guard editing != nil else { return }
        editing?.metadata.customHeaders.append(APIAuthHeaderMeta(key: ""))
        rebuildEditor()
    }

    @objc private func customHeaderToggle(_ sender: NSButton) {
        guard let idString = sender.identifier?.rawValue, let id = UUID(uuidString: idString) else { return }
        updateCustomHeader(id: id) { $0.enabled = sender.state == .on }
    }

    @objc private func customHeaderRemove(_ sender: NSButton) {
        guard let idString = sender.identifier?.rawValue, let id = UUID(uuidString: idString),
              var headers = editing?.metadata.customHeaders else { return }
        headers.removeAll { $0.id == id }
        editing?.metadata.customHeaders = headers
        editing?.customValues[id] = nil
        rebuildEditor()
    }

    @objc private func newProfileClicked() {
        commitEditing()
        let fresh = APIAuthProfile(metadata: APIAuthProfileMetadata(name: "新建鉴权"))
        store.save(fresh)
        profiles.append(fresh.metadata)
        editing = fresh
        selectedID = fresh.id
        listTable.reloadData()
        if let row = profiles.firstIndex(where: { $0.id == fresh.id }) {
            listTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        rebuildEditor()
        onChanged?()
    }

    @objc private func deleteProfileClicked() {
        guard let id = selectedID else { return }
        let alert = NSAlert()
        alert.messageText = "删除鉴权配置文件"
        alert.informativeText = "将删除此配置及其保存在钥匙串中的密钥，无法撤销。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.delete(id: id)
        editing = nil
        selectedID = nil
        profiles.removeAll { $0.id == id }
        listTable.reloadData()
        loadEditor(for: nil)
        onChanged?()
    }

    @objc private func saveClicked() {
        commitEditing()
        onChanged?()
        CaptureToast.shared.show("已保存鉴权配置", symbol: "checkmark.circle.fill")
    }

    @objc private func doneClicked() {
        if let window { window.sheetParent?.endSheet(window) }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { profiles.count }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?,
                   row: Int) -> Any? {
        guard row < profiles.count else { return nil }
        let meta = profiles[row]
        return "\(meta.name.isEmpty ? "未命名" : meta.name) · \(meta.type.displayName)"
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = listTable.selectedRow
        guard row >= 0, row < profiles.count else {
            selectedID = nil
            loadEditor(for: nil)
            return
        }
        if profiles[row].id != selectedID {
            commitEditing()
            selectedID = profiles[row].id
            loadEditor(for: selectedID)
        }
    }
}

/// Bridges NSTextField edits to a closure. NSTextField.delegate is WEAK, so the
/// owning controller must retain each sink (see `retainedDelegates`).
private final class EditorSink: NSObject, NSTextFieldDelegate {
    private let commit: (String) -> Void

    init(commit: @escaping (String) -> Void) {
        self.commit = commit
        super.init()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        commit(field.stringValue)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
