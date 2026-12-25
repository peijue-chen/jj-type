//
//  ShareDropZoneView.swift
//  jj-type
//
//  Dashed drop target on the 共享设置 page: accepts files and folders dragged
//  from Finder or opens the picker on click, highlights while a drop is
//  hovering, and hands the local file URLs to the page so it can run the same
//  copy/link choice as the pickers.
//

import AppKit

@MainActor
final class ShareDropZoneView: NSView {
    var onDrop: (([URL]) -> Void)?
    var onPick: (() -> Void)?

    private var isDropTarget = false {
        didSet {
            guard isDropTarget != oldValue else { return }
            needsDisplay = true
        }
    }

    private var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            needsDisplay = true
        }
    }

    private var hoverTracking: NSTrackingArea?
    private var mouseDownInside = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        build()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("添加要共享的文件或文件夹")
        setAccessibilityHelp("点击选择，或把文件、文件夹拖到这里")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func build() {
        let iconView = NSImageView()
        if let symbol = NSImage(systemSymbolName: "arrow.down.doc",
                                accessibilityDescription: nil) {
            iconView.image = symbol
            iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)
        }
        iconView.contentTintColor = Theme.accent
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 26).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 26).isActive = true

        let title = NSTextField(labelWithString: "把文件或文件夹拖到这里，或点击选择")
        title.font = Theme.bodyMedium()
        title.textColor = .labelColor
        let subtitle = NSTextField(labelWithString: "支持一次拖入或选择多个文件或文件夹，松开后选择复制或仅链接")
        subtitle.font = Theme.caption()
        subtitle.textColor = .secondaryLabelColor

        let textStack = NSStackView(views: [title, subtitle])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let row = NSStackView(views: [iconView, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
        ])
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking {
            removeTrackingArea(hoverTracking)
        }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self,
                                  userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Labels/icon are decorative: a click anywhere in the box must open the
    /// picker instead of being swallowed by a child control.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownInside = true
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseDownInside else { return }
        mouseDownInside = false
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onPick?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPick else { return false }
        onPick()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let lineWidth: CGFloat = 1.5
        let rect = bounds.insetBy(dx: lineWidth / 2 + 0.5, dy: lineWidth / 2 + 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        let fill: NSColor
        if isDropTarget {
            fill = Theme.accent.withAlphaComponent(0.10)
        } else if isHovered {
            fill = Theme.accent.withAlphaComponent(0.05)
        } else {
            fill = NSColor.labelColor.withAlphaComponent(0.035)
        }
        fill.setFill()
        path.fill()
        let stroke: NSColor
        if isDropTarget {
            stroke = Theme.accent
        } else if isHovered {
            stroke = Theme.accent.withAlphaComponent(0.55)
        } else {
            stroke = NSColor.labelColor.withAlphaComponent(0.22)
        }
        stroke.setStroke()
        path.lineWidth = lineWidth
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()
    }

    // MARK: - NSDraggingDestination

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = Self.fileURLs(from: sender.draggingPasteboard)
        isDropTarget = !urls.isEmpty
        return urls.isEmpty ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = Self.fileURLs(from: sender.draggingPasteboard)
        isDropTarget = !urls.isEmpty
        return urls.isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDropTarget = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        isDropTarget = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        !Self.fileURLs(from: sender.draggingPasteboard).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = Self.fileURLs(from: sender.draggingPasteboard)
        isDropTarget = false
        guard !urls.isEmpty else { return false }
        // Let the drag session finish before a modal choice alert opens.
        DispatchQueue.main.async { [weak self] in
            self?.onDrop?(urls)
        }
        return true
    }

    private static func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: options) ?? []
        var seen = Set<String>()
        var urls: [URL] = []
        for case let nsURL as NSURL in objects {
            let url = (nsURL as URL).standardizedFileURL
            guard url.isFileURL, seen.insert(url.path).inserted else { continue }
            urls.append(url)
        }
        return urls
    }
}
