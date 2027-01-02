//
//  OCRResultWindow.swift
//  jj-type
//
//  Where screenshot OCR text lands. Copy-only feedback meant a multi-line
//  recognition was impossible to review or fix before use, so the text now opens
//  here: editable (OCR misreads a 0/O or drops a line regularly), with the
//  follow-up actions attached — 复制 / 翻译 / 朗读 / 存为 TXT.
//
//  Shared singleton: the capture overlay is torn down right after recognition, so
//  a session-owned window would be released along with it.
//

import AppKit
import UniformTypeIdentifiers

final class OCRResultWindowController: NSWindowController, NSTextViewDelegate {
    static let shared = OCRResultWindowController()

    private static let frameKey = "jjtype.ocrResultFrame"

    private let textView = NSTextView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let copyButton = Theme.button("复制", symbol: "doc.on.doc")
    private let translateButton = Theme.primaryButton("翻译", symbol: "translate")
    private let speakButton = Theme.button("朗读", symbol: "speaker.wave.2")
    private let saveButton = Theme.button("存为 TXT…", symbol: "square.and.arrow.down")
    private var hasRestoredFrame = false
    /// Fires the app's translate pipeline with the panel's current text.
    var onTranslate: ((String) -> Void)?

    // DESIGNATED init, not `convenience`: this class overrides `init(coder:)`,
    // which stops Swift inheriting `NSWindowController.init(window:)`.
    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 420),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "JJType 文字识别"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 300)
        window.tabbingMode = .disallowed
        super.init(window: window)
        build()
        if let frame = UserDefaults.standard.dictionary(forKey: Self.frameKey) as? [String: Double],
           let stored = NSRect(from: frame) {
            window.setFrame(stored, display: false)
            hasRestoredFrame = true
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(frameChanged),
            name: NSWindow.didMoveNotification, object: window)
        NotificationCenter.default.addObserver(
            self, selector: #selector(frameChanged),
            name: NSWindow.didResizeNotification, object: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - UI

    private func build() {
        guard let content = window?.contentView else { return }

        statusLabel.font = Theme.caption()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = true
        textView.isRichText = false
        textView.font = Theme.body()
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.allowsUndo = true
        textView.delegate = self
        textView.autoresizingMask = []
        textView.setAccessibilityLabel("识别结果文本")

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        for button in [copyButton, translateButton, speakButton, saveButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
        }
        copyButton.target = self
        copyButton.action = #selector(copyClicked)
        translateButton.target = self
        translateButton.action = #selector(translateClicked)
        speakButton.target = self
        speakButton.action = #selector(speakClicked)
        saveButton.target = self
        saveButton.action = #selector(saveClicked)

        let actions = NSStackView(views: [statusLabel, NSView(), copyButton, speakButton,
                                          saveButton, translateButton])
        actions.orientation = .horizontal
        actions.spacing = 10
        actions.translatesAutoresizingMaskIntoConstraints = false
        // The label takes the leftover width; the buttons hug their titles.
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        content.addSubview(actions)
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            actions.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            actions.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            actions.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            scroll.leadingAnchor.constraint(equalTo: actions.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: actions.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: actions.bottomAnchor, constant: 10),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
    }

    /// Presents (or refreshes) the panel with one recognition result.
    func show(text: String, lineCount: Int) {
        textView.string = text
        statusLabel.stringValue = "识别到 \(lineCount) 行 · 可直接修改后再操作"
        statusLabel.textColor = .secondaryLabelColor
        NSApp.activate(ignoringOtherApps: true)
        if !hasRestoredFrame { window?.center() }
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(textView)
        textView.selectAll(nil)
    }

    // MARK: - Actions

    private var currentText: String {
        textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @objc private func copyClicked() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(currentText, forType: .string)
        flash("已复制到剪贴板", green: true)
    }

    @objc private func translateClicked() {
        let text = currentText
        guard !text.isEmpty else { return }
        onTranslate?(text)
    }

    /// The panel is the only stop control while speaking, so the button toggles.
    @objc private func speakClicked() {
        SpeechService.shared.toggle(currentText)
    }

    @objc private func saveClicked() {
        let text = currentText
        guard !text.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = Self.suggestedName()
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                MainActor.assumeIsolated {
                    OCRResultWindowController.shared.flash("已保存 \(url.lastPathComponent)", green: true)
                }
            } catch {
                MainActor.assumeIsolated {
                    OCRResultWindowController.shared.flash("保存失败：\(error.localizedDescription)", green: false)
                }
            }
        }
    }

    private static func suggestedName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return "识别文字 \(formatter.string(from: Date())).txt"
    }

    private func flash(_ message: String, green: Bool) {
        statusLabel.stringValue = message
        statusLabel.textColor = green ? .systemGreen : .systemRed
    }

    /// Typing after a recognition means the panel no longer mirrors the OCR
    /// output, so the header stops claiming a line count.
    func textDidChange(_ notification: Notification) {
        let lines = currentText.isEmpty ? 0 : currentText.split(separator: "\n",
                                                                omittingEmptySubsequences: false).count
        statusLabel.stringValue = "\(lines) 行 · 已编辑"
        statusLabel.textColor = .secondaryLabelColor
    }

    @objc private func frameChanged() {
        guard let frame = window?.frame else { return }
        UserDefaults.standard.set(["x": frame.origin.x, "y": frame.origin.y,
                                   "w": frame.size.width, "h": frame.size.height],
                                  forKey: Self.frameKey)
    }
}

private extension NSRect {
    /// Restores a stored frame; a half-written dictionary (or a screen that went
    /// away) must not produce a zero-size window.
    init?(from dictionary: [String: Double]) {
        guard let x = dictionary["x"], let y = dictionary["y"],
              let w = dictionary["w"], let h = dictionary["h"], w >= 200, h >= 120 else {
            return nil
        }
        self.init(x: x, y: y, width: w, height: h)
    }
}
