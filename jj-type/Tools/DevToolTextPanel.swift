//
//  DevToolTextPanel.swift
//  jj-type
//
//  The 文本 half of the 开发工具 window: 文本处理 (case / naming / whitespace /
//  statistics), 正则测试 and 文本对比. Pure logic lives in
//  DevToolTextTransforms / DevToolRegex / TextDiff; this view only renders.
//  `clear()` drops every stored document so closing the window never keeps a
//  large text alive (same memory rule as the converter half).
//

import AppKit

@MainActor
final class DevToolTextPanel: NSView {
    private let tabControl = NSSegmentedControl(
        labels: ["文本处理", "正则测试", "文本对比"],
        trackingMode: .selectOne,
        target: nil,
        action: nil)
    private let paneContainer = NSView()
    private var panes: [NSView] = []

    // 文本处理
    private let processingInput = NSTextView(usingTextLayoutManager: true)
    private let processingResult = NSTextView(usingTextLayoutManager: true)
    private let processingStatus = NSTextField(labelWithString: "")

    // 正则测试
    private let patternField = NSTextField()
    private let replacementField = NSTextField()
    private let ignoreCaseBox = NSButton(checkboxWithTitle: "忽略大小写 i", target: nil, action: nil)
    private let multilineBox = NSButton(checkboxWithTitle: "多行 m", target: nil, action: nil)
    private let dotallBox = NSButton(checkboxWithTitle: "单行模式 s", target: nil, action: nil)
    private let regexInput = NSTextView(usingTextLayoutManager: true)
    private let regexResult = NSTextView(usingTextLayoutManager: true)
    private let regexStatus = NSTextField(labelWithString: "")

    // 文本对比
    private let diffLeft = NSTextView(usingTextLayoutManager: true)
    private let diffRight = NSTextView(usingTextLayoutManager: true)
    private let diffResult = NSTextView(usingTextLayoutManager: true)
    private let diffIgnoreTrailing = NSButton(checkboxWithTitle: "忽略行尾空白", target: nil, action: nil)
    private let diffStatus = NSTextField(labelWithString: "")
    private var diffGeneration = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        tabControl.segmentStyle = .rounded
        tabControl.selectedSegment = 0
        tabControl.target = self
        tabControl.action = #selector(tabChanged(_:))
        tabControl.translatesAutoresizingMaskIntoConstraints = false

        paneContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tabControl)
        addSubview(paneContainer)
        NSLayoutConstraint.activate([
            tabControl.topAnchor.constraint(equalTo: topAnchor),
            tabControl.centerXAnchor.constraint(equalTo: centerXAnchor),
            paneContainer.topAnchor.constraint(equalTo: tabControl.bottomAnchor, constant: 10),
            paneContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            paneContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            paneContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        buildProcessingPane()
        buildRegexPane()
        buildDiffPane()
        selectPane(0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Public API

    func clear() {
        for view in [processingInput, processingResult, regexInput, regexResult,
                     diffLeft, diffRight] {
            view.string = ""
            view.undoManager?.removeAllActions()
        }
        diffResult.string = ""
        diffGeneration += 1
        patternField.stringValue = ""
        replacementField.stringValue = ""
        ignoreCaseBox.state = .off
        multilineBox.state = .off
        dotallBox.state = .off
        diffIgnoreTrailing.state = .off
        setStatus(processingStatus, "", color: .secondaryLabelColor)
        setStatus(regexStatus, "", color: .secondaryLabelColor)
        setStatus(diffStatus, "", color: .secondaryLabelColor)
    }

    func focusActiveInput() {
        switch tabControl.selectedSegment {
        case 0:
            window?.makeFirstResponder(processingInput)
        case 1:
            window?.makeFirstResponder(regexInput)
        case 2:
            window?.makeFirstResponder(diffLeft)
        default:
            break
        }
    }

    // MARK: - Building blocks

    private func configureTextView(_ view: NSTextView, editable: Bool, richText: Bool = false) {
        view.font = Theme.mono()
        view.isRichText = richText
        view.isEditable = editable
        view.isSelectable = true
        view.allowsUndo = editable
        view.backgroundColor = .textBackgroundColor
        view.textContainerInset = NSSize(width: 6, height: 6)
        view.autoresizingMask = [.width]
    }

    private func makeScroll(for document: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.masksToBounds = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    private func chip(_ title: String, action: Selector, tag: Int = 0) -> NSButton {
        let button = Theme.button(title)
        button.controlSize = .small
        button.font = .systemFont(ofSize: 12)
        button.target = self
        button.action = action
        button.tag = tag
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    private func rowLabel(_ title: String) -> NSTextField {
        let label = Theme.formLabel(title)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: 52).isActive = true
        return label
    }

    private func configureStatus(_ label: NSTextField) {
        label.font = Theme.caption()
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
    }

    private func addFullWidth(_ view: NSView, to card: CardView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        card.content.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: card.widthAnchor,
                                    constant: -Theme.cardPadding * 2).isActive = true
    }

    private func addPane(_ builder: () -> NSView) {
        let pane = builder()
        pane.translatesAutoresizingMaskIntoConstraints = false
        paneContainer.addSubview(pane)
        NSLayoutConstraint.activate([
            pane.leadingAnchor.constraint(equalTo: paneContainer.leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: paneContainer.trailingAnchor),
            pane.topAnchor.constraint(equalTo: paneContainer.topAnchor),
            pane.bottomAnchor.constraint(equalTo: paneContainer.bottomAnchor),
        ])
        panes.append(pane)
    }

    // MARK: - 文本处理

    private func buildProcessingPane() {
        addPane {
            let pane = NSView()
            configureTextView(processingInput, editable: true)
            configureTextView(processingResult, editable: false)

            let inputCard = Theme.card()
            inputCard.content.distribution = .fill
            inputCard.content.addArrangedSubview(Theme.sectionHeader("输入"))
            let inputScroll = makeScroll(for: processingInput)
            inputScroll.heightAnchor.constraint(equalToConstant: 130).isActive = true
            addFullWidth(inputScroll, to: inputCard)

            var rows: [NSView] = []
            let caseButtons = DevToolTextTransforms.CaseStyle.allCases.enumerated().map { index, style in
                chip(style.title, action: #selector(caseClicked(_:)), tag: index)
            }
            rows.append(chipRow("大小写", buttons: caseButtons))
            let namingButtons = DevToolTextTransforms.NamingStyle.allCases.enumerated().map { index, style in
                chip(style.title, action: #selector(namingClicked(_:)), tag: index)
            }
            rows.append(chipRow("命名", buttons: namingButtons))
            let whitespaceButtons = DevToolTextTransforms.WhitespaceMode.allCases.enumerated().map { index, mode in
                chip(mode.title, action: #selector(whitespaceClicked(_:)), tag: index)
            }
            rows.append(chipRow("空白", buttons: whitespaceButtons))
            rows.append(chipRow("统计", buttons: [
                chip("统计信息", action: #selector(statisticsClicked)),
            ]))

            let grid = NSStackView(views: rows)
            grid.orientation = .vertical
            grid.alignment = .leading
            grid.spacing = 8
            grid.translatesAutoresizingMaskIntoConstraints = false
            addFullWidth(grid, to: inputCard)

            let resultCard = Theme.card()
            resultCard.content.distribution = .fill
            resultCard.content.addArrangedSubview(Theme.sectionHeader("结果"))
            let resultScroll = makeScroll(for: processingResult)
            resultScroll.setContentHuggingPriority(.init(1), for: .vertical)
            resultScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
            addFullWidth(resultScroll, to: resultCard)

            configureStatus(processingStatus)
            let copyButton = chip("复制结果", action: #selector(copyProcessingResult))
            let statusRow = NSStackView(views: [copyButton, processingStatus])
            statusRow.orientation = .horizontal
            statusRow.alignment = .centerY
            statusRow.spacing = 10
            statusRow.translatesAutoresizingMaskIntoConstraints = false
            addFullWidth(statusRow, to: resultCard)

            pane.addSubview(inputCard)
            pane.addSubview(resultCard)
            NSLayoutConstraint.activate([
                inputCard.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                inputCard.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                inputCard.topAnchor.constraint(equalTo: pane.topAnchor),
                resultCard.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                resultCard.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                resultCard.topAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: 12),
                resultCard.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            ])
            return pane
        }
    }

    private func chipRow(_ title: String, buttons: [NSButton]) -> NSStackView {
        let row = NSStackView(views: [rowLabel(title)] + buttons)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func applyProcessing(_ label: String, transform: (String) -> String) {
        let text = processingInput.string
        guard !text.isEmpty else {
            setStatus(processingStatus, "请先输入内容", color: .systemRed)
            return
        }
        let output = transform(text)
        processingResult.string = output
        setStatus(processingStatus, "\(label)完成 · \(Self.sizeText(output))",
                  color: .secondaryLabelColor)
    }

    @objc private func caseClicked(_ sender: NSButton) {
        let styles = DevToolTextTransforms.CaseStyle.allCases
        guard sender.tag >= 0, sender.tag < styles.count else { return }
        let style = styles[sender.tag]
        applyProcessing("大小写 · \(style.title)") {
            DevToolTextTransforms.applyCase($0, style: style)
        }
    }

    @objc private func namingClicked(_ sender: NSButton) {
        let styles = DevToolTextTransforms.NamingStyle.allCases
        guard sender.tag >= 0, sender.tag < styles.count else { return }
        let style = styles[sender.tag]
        applyProcessing("命名 · \(style.title)") {
            DevToolTextTransforms.applyNaming($0, style: style)
        }
    }

    @objc private func whitespaceClicked(_ sender: NSButton) {
        let modes = DevToolTextTransforms.WhitespaceMode.allCases
        guard sender.tag >= 0, sender.tag < modes.count else { return }
        let mode = modes[sender.tag]
        applyProcessing("空白 · \(mode.title)") {
            DevToolTextTransforms.applyWhitespace($0, mode: mode)
        }
    }

    @objc private func statisticsClicked() {
        let text = processingInput.string
        guard !text.isEmpty else {
            setStatus(processingStatus, "请先输入内容", color: .systemRed)
            return
        }
        let stats = DevToolTextTransforms.statistics(text)
        processingResult.string = DevToolTextTransforms.formatStatistics(stats)
        setStatus(processingStatus, "统计完成", color: .secondaryLabelColor)
    }

    @objc private func copyProcessingResult() {
        copyToPasteboard(processingResult.string)
    }

    // MARK: - 正则测试

    private func buildRegexPane() {
        addPane {
            let pane = NSView()
            configureTextView(regexInput, editable: true)
            configureTextView(regexResult, editable: false)

            patternField.placeholderString = "(\\w+)@(\\w+\\.\\w+)"
            patternField.font = Theme.mono()
            patternField.controlSize = .small
            patternField.translatesAutoresizingMaskIntoConstraints = false
            patternField.setContentHuggingPriority(.init(1), for: .horizontal)
            replacementField.placeholderString = "$1 -> $2"
            replacementField.font = Theme.mono()
            replacementField.controlSize = .small
            replacementField.translatesAutoresizingMaskIntoConstraints = false
            replacementField.setContentHuggingPriority(.init(1), for: .horizontal)

            for box in [ignoreCaseBox, multilineBox, dotallBox] {
                box.controlSize = .small
                box.font = .systemFont(ofSize: 12)
                box.state = .off
                box.translatesAutoresizingMaskIntoConstraints = false
            }

            let patternRow = NSStackView(views: [rowLabel("表达式"), patternField])
            patternRow.orientation = .horizontal
            patternRow.alignment = .centerY
            patternRow.spacing = 8
            patternRow.distribution = .fill
            patternRow.translatesAutoresizingMaskIntoConstraints = false

            let flagsRow = NSStackView(views: [ignoreCaseBox, multilineBox, dotallBox])
            flagsRow.orientation = .horizontal
            flagsRow.alignment = .centerY
            flagsRow.spacing = 12
            flagsRow.translatesAutoresizingMaskIntoConstraints = false

            let testButton = chip("测试匹配", action: #selector(regexTestClicked))
            let replaceButton = chip("替换", action: #selector(regexReplaceClicked))
            let replaceRow = NSStackView(views: [rowLabel("替换为"), replacementField,
                                                 testButton, replaceButton])
            replaceRow.orientation = .horizontal
            replaceRow.alignment = .centerY
            replaceRow.spacing = 8
            replaceRow.distribution = .fill
            replaceRow.translatesAutoresizingMaskIntoConstraints = false

            let controlsCard = Theme.card()
            controlsCard.content.distribution = .fill
            controlsCard.content.addArrangedSubview(Theme.sectionHeader("正则表达式"))
            addFullWidth(patternRow, to: controlsCard)
            addFullWidth(flagsRow, to: controlsCard)
            addFullWidth(replaceRow, to: controlsCard)

            let inputCard = Theme.card()
            inputCard.content.distribution = .fill
            inputCard.content.addArrangedSubview(Theme.sectionHeader("待测试文本"))
            let inputScroll = makeScroll(for: regexInput)
            inputScroll.heightAnchor.constraint(equalToConstant: 100).isActive = true
            addFullWidth(inputScroll, to: inputCard)

            let resultCard = Theme.card()
            resultCard.content.distribution = .fill
            resultCard.content.addArrangedSubview(Theme.sectionHeader("结果"))
            let resultScroll = makeScroll(for: regexResult)
            resultScroll.setContentHuggingPriority(.init(1), for: .vertical)
            resultScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
            addFullWidth(resultScroll, to: resultCard)

            configureStatus(regexStatus)
            let copyButton = chip("复制结果", action: #selector(copyRegexResult))
            let statusRow = NSStackView(views: [copyButton, regexStatus])
            statusRow.orientation = .horizontal
            statusRow.alignment = .centerY
            statusRow.spacing = 10
            statusRow.translatesAutoresizingMaskIntoConstraints = false
            addFullWidth(statusRow, to: resultCard)

            pane.addSubview(controlsCard)
            pane.addSubview(inputCard)
            pane.addSubview(resultCard)
            NSLayoutConstraint.activate([
                controlsCard.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                controlsCard.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                controlsCard.topAnchor.constraint(equalTo: pane.topAnchor),
                inputCard.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                inputCard.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                inputCard.topAnchor.constraint(equalTo: controlsCard.bottomAnchor, constant: 10),
                resultCard.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                resultCard.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                resultCard.topAnchor.constraint(equalTo: inputCard.bottomAnchor, constant: 10),
                resultCard.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            ])
            return pane
        }
    }

    private var regexOptions: DevToolRegex.Options {
        var options = DevToolRegex.Options()
        options.ignoreCase = ignoreCaseBox.state == .on
        options.multiline = multilineBox.state == .on
        options.dotMatchesNewlines = dotallBox.state == .on
        return options
    }

    @objc private func regexTestClicked() {
        let pattern = patternField.stringValue
        let text = regexInput.string
        do {
            let matches = try DevToolRegex.matches(pattern: pattern, in: text,
                                                   options: regexOptions)
            regexResult.string = DevToolRegex.formatMatches(matches, pattern: pattern)
            setStatus(regexStatus,
                      matches.isEmpty ? "未找到匹配" : "共 \(matches.count) 处匹配",
                      color: .secondaryLabelColor)
        } catch {
            regexResult.string = ""
            setStatus(regexStatus, error.localizedDescription, color: .systemRed)
        }
    }

    @objc private func regexReplaceClicked() {
        let pattern = patternField.stringValue
        let text = regexInput.string
        do {
            let outcome = try DevToolRegex.replace(pattern: pattern,
                                                   in: text,
                                                   template: replacementField.stringValue,
                                                   options: regexOptions)
            regexResult.string = outcome.output
            setStatus(regexStatus,
                      "替换 \(outcome.count) 处 · \(Self.sizeText(outcome.output))",
                      color: .secondaryLabelColor)
        } catch {
            regexResult.string = ""
            setStatus(regexStatus, error.localizedDescription, color: .systemRed)
        }
    }

    @objc private func copyRegexResult() {
        copyToPasteboard(regexResult.string)
    }

    // MARK: - 文本对比

    private func buildDiffPane() {
        addPane {
            let pane = NSView()
            configureTextView(diffLeft, editable: true)
            configureTextView(diffRight, editable: true)
            configureTextView(diffResult, editable: false, richText: true)

            let leftCard = Theme.card()
            leftCard.content.distribution = .fill
            leftCard.content.addArrangedSubview(Theme.sectionHeader("原文"))
            let leftScroll = makeScroll(for: diffLeft)
            leftScroll.heightAnchor.constraint(equalToConstant: 130).isActive = true
            addFullWidth(leftScroll, to: leftCard)

            let rightCard = Theme.card()
            rightCard.content.distribution = .fill
            rightCard.content.addArrangedSubview(Theme.sectionHeader("修改后"))
            let rightScroll = makeScroll(for: diffRight)
            rightScroll.heightAnchor.constraint(equalToConstant: 130).isActive = true
            addFullWidth(rightScroll, to: rightCard)

            let inputRow = NSStackView(views: [leftCard, rightCard])
            inputRow.orientation = .horizontal
            inputRow.alignment = .top
            inputRow.distribution = .fill
            inputRow.spacing = 10
            inputRow.translatesAutoresizingMaskIntoConstraints = false
            leftCard.widthAnchor.constraint(equalTo: rightCard.widthAnchor).isActive = true

            diffIgnoreTrailing.controlSize = .small
            diffIgnoreTrailing.font = .systemFont(ofSize: 12)
            diffIgnoreTrailing.state = .off
            diffIgnoreTrailing.translatesAutoresizingMaskIntoConstraints = false
            let compareButton = Theme.primaryButton("对比", symbol: "arrow.left.arrow.right")
            compareButton.target = self
            compareButton.action = #selector(diffCompareClicked)
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let controlsRow = NSStackView(views: [diffIgnoreTrailing, spacer, compareButton])
            controlsRow.orientation = .horizontal
            controlsRow.alignment = .centerY
            controlsRow.spacing = 10
            controlsRow.translatesAutoresizingMaskIntoConstraints = false

            let resultCard = Theme.card()
            resultCard.content.distribution = .fill
            resultCard.content.addArrangedSubview(Theme.sectionHeader("差异"))
            let resultScroll = makeScroll(for: diffResult)
            resultScroll.setContentHuggingPriority(.init(1), for: .vertical)
            resultScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
            addFullWidth(resultScroll, to: resultCard)

            configureStatus(diffStatus)
            let copyButton = chip("复制结果", action: #selector(copyDiffResult))
            let statusRow = NSStackView(views: [copyButton, diffStatus])
            statusRow.orientation = .horizontal
            statusRow.alignment = .centerY
            statusRow.spacing = 10
            statusRow.translatesAutoresizingMaskIntoConstraints = false
            addFullWidth(statusRow, to: resultCard)

            pane.addSubview(inputRow)
            pane.addSubview(controlsRow)
            pane.addSubview(resultCard)
            NSLayoutConstraint.activate([
                inputRow.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                inputRow.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                inputRow.topAnchor.constraint(equalTo: pane.topAnchor),
                controlsRow.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                controlsRow.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                controlsRow.topAnchor.constraint(equalTo: inputRow.bottomAnchor, constant: 10),
                resultCard.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                resultCard.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
                resultCard.topAnchor.constraint(equalTo: controlsRow.bottomAnchor, constant: 10),
                resultCard.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            ])
            return pane
        }
    }

    @objc private func diffCompareClicked() {
        let old = diffLeft.string
        let new = diffRight.string
        let ignoreTrailing = diffIgnoreTrailing.state == .on
        diffGeneration += 1
        guard !old.isEmpty || !new.isEmpty else {
            diffResult.string = ""
            setStatus(diffStatus, "请输入要对比的两段文本", color: .systemRed)
            return
        }
        let generation = diffGeneration
        setStatus(diffStatus, "正在对比…", color: .secondaryLabelColor)
        Task.detached(priority: .userInitiated) {
            let result = TextDiff.compute(old: old, new: new,
                                          ignoreTrailingWhitespace: ignoreTrailing)
            let identical = result.isIdentical
            let unified = identical ? "" : TextDiff.unified(result)
            let insertions = result.insertions
            let deletions = result.deletions
            await MainActor.run { [weak self] in
                guard let self, self.diffGeneration == generation else { return }
                if identical {
                    self.diffResult.string = "两个文本完全相同"
                    self.setStatus(self.diffStatus, "两个文本完全相同",
                                   color: .secondaryLabelColor)
                    return
                }
                self.showAttributedDiff(unified)
                self.setStatus(self.diffStatus,
                               "新增 \(insertions) 行 · 删除 \(deletions) 行",
                               color: .secondaryLabelColor)
            }
        }
    }

    private func showAttributedDiff(_ unified: String) {
        let lines = unified.components(separatedBy: "\n")
        let font = Theme.mono()
        let attributed = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            let color: NSColor
            if line.hasPrefix("@@") {
                color = Theme.accent
            } else if line.hasPrefix("+") {
                color = .systemGreen
            } else if line.hasPrefix("-") {
                color = .systemRed
            } else {
                color = .labelColor
            }
            let suffix = index == lines.count - 1 ? "" : "\n"
            attributed.append(NSAttributedString(string: line + suffix, attributes: [
                .font: font,
                .foregroundColor: color,
            ]))
        }
        diffResult.textStorage?.setAttributedString(attributed)
    }

    @objc private func copyDiffResult() {
        copyToPasteboard(diffResult.string)
    }

    // MARK: - Helpers

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        selectPane(sender.selectedSegment)
        focusActiveInput()
    }

    private func selectPane(_ index: Int) {
        guard index >= 0, index < panes.count else { return }
        tabControl.selectedSegment = index
        for (paneIndex, pane) in panes.enumerated() {
            pane.isHidden = paneIndex != index
        }
    }

    private func setStatus(_ label: NSTextField, _ text: String, color: NSColor) {
        label.textColor = color
        label.stringValue = text
    }

    private func copyToPasteboard(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        CaptureToast.shared.show("已复制结果", symbol: "doc.on.doc")
    }

    private static func sizeText(_ text: String) -> String {
        let bytes = text.utf8.count
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576)
        }
        if bytes >= 1024 {
            return String(format: "%.0f KB", Double(bytes) / 1024)
        }
        return "\(bytes) 字节"
    }
}
