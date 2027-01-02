//
//  Theme.swift
//  jj-type
//
//  Shared design system for every window in the app: type scale, card
//  containers, tinted icon tiles, primary/secondary buttons and hint labels.
//  Colors derive from semantic label colors so light/dark mode both work
//  without a single hardcoded background.
//
//  Design language: macOS System Settings — sidebar + grouped rounded cards,
//  one accent per feature area, generous whitespace, 8/10/12 corner radii.
//

import AppKit

enum Theme {

    // MARK: - Type scale

    static func pageTitle() -> NSFont { .systemFont(ofSize: 22, weight: .bold) }
    static func sectionTitle() -> NSFont { .systemFont(ofSize: 13, weight: .semibold) }
    static func body() -> NSFont { .systemFont(ofSize: 13) }
    static func bodyMedium() -> NSFont { .systemFont(ofSize: 13, weight: .medium) }
    static func caption() -> NSFont { .systemFont(ofSize: 11) }
    static func mono() -> NSFont { .monospacedSystemFont(ofSize: 12, weight: .medium) }

    // MARK: - Metrics

    static let cornerRadius: CGFloat = 10
    static let cardPadding: CGFloat = 14
    static let rowSpacing: CGFloat = 10

    // MARK: - Brand accent

    /// The app icon's violet. Every accent in the UI uses this instead of
    /// `controlAccentColor`: the system accent follows the user's macOS
    /// highlight color (blue by default) and looked foreign next to the
    /// indigo→violet icon — the "划词那里蓝色有点怪" report.
    static let accent = NSColor(srgbRed: 0.45, green: 0.27, blue: 0.92, alpha: 1)
    /// Deeper indigo end of the icon gradient (emphasis / hover variants).
    static let accentDeep = NSColor(srgbRed: 0.23, green: 0.25, blue: 0.86, alpha: 1)

    // MARK: - Buttons

    /// Accent-filled emphasis button (save / primary action).
    static func primaryButton(_ title: String, symbol: String? = nil) -> NSButton {
        AccentButton(title: title, symbol: symbol)
    }

    /// Accent-filled push button: violet gradient fill, white semibold title
    /// and white symbol, drawn by hand.
    ///
    /// The stock rounded bezel is not used because macOS 26 ignores
    /// `bezelColor` for it — the button fell back to the gray glass bezel with
    /// our forced white title ("灰底白字"), and AppKit never tints the bezel's
    /// symbol white (the black + icon). And it intermittently repaints the
    /// title in the plain label colour after disable / re-enable, which is why
    /// the styled title is re-applied on every state change. Drawing the fill
    /// ourselves keeps enabled / hover / pressed / disabled fully under our
    /// control: a disabled button is a quiet neutral fill with secondary text,
    /// not white-on-gray.
    final class AccentButton: NSButton {
        private var styledTitle = ""
        private var applyingStyle = false
        private var hovered = false
        private var hoverTracking: NSTrackingArea?

        init(title: String, symbol: String?) {
            super.init(frame: .zero)
            isBordered = false
            bezelStyle = .regularSquare
            focusRingType = .none
            imagePosition = .imageLeading
            imageScaling = .scaleProportionallyDown
            // Without this the borderless cell pins the symbol to the leading
            // edge and centres the title, leaving a wide gap ("+      新建").
            imageHugsTitle = true
            if let symbol,
               let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                self.image = image
            }
            self.title = title
            restyle()
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var title: String {
            didSet {
                guard !applyingStyle, title != styledTitle else { return }
                restyle()
                invalidateIntrinsicContentSize()
            }
        }

        override var isEnabled: Bool {
            didSet {
                guard isEnabled != oldValue else { return }
                restyle()
                needsDisplay = true
            }
        }

        override var intrinsicContentSize: NSSize {
            var size = super.intrinsicContentSize
            size.width += 24
            size.height = max(size.height, 16) + 10
            return size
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
            hovered = true
            needsDisplay = true
        }

        override func mouseExited(with event: NSEvent) {
            super.mouseExited(with: event)
            hovered = false
            needsDisplay = true
        }

        override func highlight(_ flag: Bool) {
            super.highlight(flag)
            needsDisplay = true
        }

        override func mouseUp(with event: NSEvent) {
            super.mouseUp(with: event)
            restyle()
            needsDisplay = true
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            restyle()
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            let radius: CGFloat = 7
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                    xRadius: radius,
                                    yRadius: radius)
            if isEnabled {
                NSGradient(colors: [Theme.accentDeep, Theme.accent])?.draw(in: path,
                                                                           angle: 90)
                if isHighlighted {
                    NSColor.black.withAlphaComponent(0.14).setFill()
                    path.fill()
                } else if hovered {
                    NSColor.white.withAlphaComponent(0.10).setFill()
                    path.fill()
                }
            } else {
                NSColor.labelColor.withAlphaComponent(0.07).setFill()
                path.fill()
            }
            super.draw(dirtyRect)
        }

        private func restyle() {
            let text = title
            let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            let color: NSColor = isEnabled ? .white : .secondaryLabelColor
            applyingStyle = true
            styledTitle = text
            self.font = font
            contentTintColor = color
            attributedTitle = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color,
            ])
            applyingStyle = false
        }
    }

    /// Regular rounded push button.
    static func button(_ title: String, symbol: String? = nil) -> NSButton {
        baseButton(title, symbol: symbol)
    }

    /// Borderless icon-only button (speaker / stop affordances in card
    /// headers). Fixed 22×20 hit area so a bare glyph stays clickable.
    static func iconButton(symbol: String, toolTip: String? = nil) -> NSButton {
        let button = NSButton(title: "", target: nil, action: nil)
        button.bezelStyle = .inline
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = toolTip
        button.setAccessibilityLabel(toolTip)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 22),
            button.heightAnchor.constraint(equalToConstant: 20),
        ])
        setSymbol(symbol, on: button)
        return button
    }

    /// Swaps an icon button's glyph (speaker ↔ stop) without rebuilding it.
    static func setSymbol(_ symbol: String, on button: NSButton) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    private static func baseButton(_ title: String, symbol: String?) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.font = .systemFont(ofSize: 13)
        if let symbol,
           let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            button.image = image
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleProportionallyDown
        }
        return button
    }

    // MARK: - Text

    static func hint(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = caption()
        field.textColor = .secondaryLabelColor
        field.lineBreakMode = .byWordWrapping
        return field
    }

    static func sectionHeader(_ title: String) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.font = sectionTitle()
        field.textColor = .secondaryLabelColor
        return field
    }

    /// Right-aligned secondary label used in front of form controls.
    static func formLabel(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = body()
        field.textColor = .secondaryLabelColor
        field.alignment = .right
        return field
    }

    // MARK: - Cards

    /// Rounded grouped container (System Settings style). Add arranged rows to
    /// `content`; the card sizes itself to the content plus padding.
    static func card() -> CardView { CardView() }

    /// Full-width hairline separator for use inside cards.
    static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    // MARK: - Menu bar brand mark

    /// Template "JJ▮" wordmark for the status item — the app icon's identity in
    /// one glance, monochrome so the system tints it for light/dark menu bars.
    static func menuBarImage() -> NSImage? {
        let text = NSAttributedString(
            string: "JJ",
            attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .heavy)])
        let textSize = text.size()
        guard textSize.width > 0, textSize.height > 0 else { return nil }

        let cursorWidth: CGFloat = 3
        let cursorHeight = textSize.height * 0.66
        let gap: CGFloat = 2
        let size = NSSize(width: ceil(textSize.width + gap + cursorWidth),
                          height: ceil(textSize.height))

        let image = NSImage(size: size)
        image.lockFocus()
        text.draw(at: NSPoint(x: 0, y: (size.height - textSize.height) / 2))
        let cursor = NSRect(x: textSize.width + gap,
                            y: (size.height - cursorHeight) / 2,
                            width: cursorWidth, height: cursorHeight)
        NSBezierPath(roundedRect: cursor, xRadius: 1.5, yRadius: 1.5).fill()
        image.unlockFocus()
        image.isTemplate = true
        return image
    }
}

/// Rounded grouped container whose fill/border re-resolve on appearance
/// changes via `updateLayer` (both light and dark without manual tracking).
final class CardView: NSView {
    let content = NSStackView()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = Theme.rowSpacing
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let pad = Theme.cardPadding
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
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

    /// Separates two logical groups inside one card with a hairline.
    func addSeparator() {
        content.addArrangedSubview(Theme.separator())
    }
}

/// Small rounded-square tile with a vertical gradient and a white SF Symbol —
/// the visual signature of macOS System Settings rows and sidebars.
final class IconTileView: NSView {
    private let gradientLayer = CAGradientLayer()
    private let imageView = NSImageView()
    private var currentSymbol = ""
    private var currentColors: [NSColor] = []

    init(symbol: String, side: CGFloat, colors: [NSColor]) {
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true

        currentSymbol = symbol
        currentColors = colors
        gradientLayer.colors = colors.map(\.cgColor)
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 1)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 0)
        gradientLayer.cornerRadius = side * 0.28
        layer?.addSublayer(gradientLayer)

        // Never leave a bare gradient: a mistyped symbol name (SF Symbols has
        // no `app.badge.minus`, for instance) used to render an empty tile.
        imageView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "square.dashed",
                       accessibilityDescription: nil)
        imageView.contentTintColor = .white
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        // Every tile sits beside its own text label, so VoiceOver must announce
        // the row once instead of reading an unlabeled image first.
        setAccessibilityElement(false)
        imageView.setAccessibilityElement(false)

        let inset = side * 0.22
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Swaps the glyph and gradient (download rows recolour per state without
    /// rebuilding the tile every tick). No-ops when nothing changed.
    func update(symbol: String, colors: [NSColor]) {
        let colorsChanged = colors.count != currentColors.count
            || !zip(colors, currentColors).allSatisfy { $0.isEqual($1) }
        guard symbol != currentSymbol || colorsChanged else { return }
        currentSymbol = symbol
        currentColors = colors
        gradientLayer.colors = colors.map(\.cgColor)
        imageView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "square.dashed",
                       accessibilityDescription: nil)
    }

    override func layout() {
        super.layout()
        gradientLayer.frame = bounds
        gradientLayer.cornerRadius = bounds.width * 0.28
    }
}
