//
//  CaptureToast.swift
//  jj-type
//
//  Transient HUD feedback for screenshot actions ("已识别 12 行文字，已复制到
//  剪贴板"). One reused panel: it never takes focus, never intercepts clicks and
//  dismisses itself, so it can be shown after the overlay is already gone.
//

import AppKit
import CoreGraphics

/// Visual effect container that keeps its hairline border in sync with the
/// effective appearance (light / dark mode).
@MainActor
private final class ToastBackgroundView: NSVisualEffectView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorder()
    }

    func updateBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
        }
    }
}

@MainActor
final class CaptureToast {
    static let shared = CaptureToast()

    private var panel: NSPanel?
    private var container: ToastBackgroundView?
    private var badge: NSView?
    private var iconView: NSImageView?
    private var label: NSTextField?
    private var dismissTask: Task<Void, Never>?

    private let font = NSFont.systemFont(ofSize: 13, weight: .medium)
    private let iconSide: CGFloat = 15
    private let badgeSide: CGFloat = 28
    private let paddingH: CGFloat = 14
    private let paddingV: CGFloat = 10
    private let spacing: CGFloat = 10
    private let maxTextWidth: CGFloat = 380
    private let minHeight: CGFloat = 44
    private let cornerRadius: CGFloat = 16

    private init() {}

    /// Shows `message` near the bottom of the screen that holds the pointer.
    func show(_ message: String, symbol: String = "checkmark.circle.fill", duration: TimeInterval = 1.8) {
        let panel = panel ?? makePanel()
        let tint = tintColor(for: symbol)

        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iconView?.image = image
        iconView?.contentTintColor = tint
        badge?.layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor

        let metrics = measure(message)
        let width = paddingH * 2 + badgeSide + spacing + metrics.width
        let height = max(minHeight, metrics.height + paddingV * 2)
        let size = NSSize(width: ceil(width), height: ceil(height))

        label?.attributedStringValue = attributedText(message)
        layout(size: size, textHeight: metrics.height)

        dismissTask?.cancel()
        let target = targetFrame(size: size)

        if panel.isVisible {
            // Replacing a message ("正在识别…" → "已识别 N 行"): no fade flash.
            panel.alphaValue = 1
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(target, display: true)
            }
        } else {
            var start = target
            start.origin.y -= 8
            panel.setFrame(start, display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(target, display: true)
            }
        }

        dismissTask = Task { [weak self] in
            let nanoseconds = UInt64(max(0.4, duration) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.fadeOut()
        }
    }

    func hide() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
    }

    // MARK: - Content

    private func attributedText(_ message: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.lineSpacing = 2
        style.alignment = .left
        return NSAttributedString(string: message, attributes: [
            .font: font,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style
        ])
    }

    /// Measures full wrapped text; never truncates.
    private func measure(_ message: String) -> (width: CGFloat, height: CGFloat) {
        let text = attributedText(message)
        let bounds = text.boundingRect(
            with: NSSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        let width = min(maxTextWidth, ceil(bounds.width) + 2)
        let height = ceil(bounds.height) + 2
        return (width, height)
    }

    private func tintColor(for symbol: String) -> NSColor {
        let lower = symbol.lowercased()
        if lower.contains("exclamationmark") || lower.contains("xmark") || lower.contains("warning") {
            return .systemOrange
        }
        if lower.contains("checkmark") {
            return .systemGreen
        }
        return .controlAccentColor
    }

    // MARK: - Panel

    private func makePanel() -> NSPanel {
        let created = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: minHeight),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered,
                              defer: false)
        created.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 4)
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.isReleasedWhenClosed = false
        created.hidesOnDeactivate = false
        created.ignoresMouseEvents = true

        let effect = ToastBackgroundView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.updateBorder()
        created.contentView = effect
        container = effect

        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.cornerRadius = badgeSide / 2
        badge.layer?.masksToBounds = true
        effect.addSubview(badge)
        self.badge = badge

        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyUpOrDown
        badge.addSubview(icon)
        iconView = icon

        let text = NSTextField(wrappingLabelWithString: "")
        text.font = font
        text.textColor = .labelColor
        text.alignment = .left
        text.lineBreakMode = .byWordWrapping
        text.maximumNumberOfLines = 0
        text.cell?.wraps = true
        text.cell?.isScrollable = false
        text.cell?.truncatesLastVisibleLine = false
        text.drawsBackground = false
        text.isBezeled = false
        effect.addSubview(text)
        label = text

        panel = created
        return created
    }

    private func layout(size: NSSize, textHeight: CGFloat) {
        guard let container, let label, let badge, let icon = iconView else { return }
        container.frame = NSRect(origin: .zero, size: size)
        container.layer?.cornerRadius = min(cornerRadius, size.height / 2)

        let badgeY = (size.height - badgeSide) / 2
        badge.frame = NSRect(x: paddingH, y: badgeY, width: badgeSide, height: badgeSide)
        icon.frame = NSRect(x: (badgeSide - iconSide) / 2,
                            y: (badgeSide - iconSide) / 2,
                            width: iconSide,
                            height: iconSide)

        let textX = paddingH + badgeSide + spacing
        let textWidth = size.width - textX - paddingH
        let textY = (size.height - textHeight) / 2
        label.frame = NSRect(x: textX, y: textY, width: textWidth, height: textHeight)
    }

    private func targetFrame(size: NSSize) -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? CGRect(origin: .zero, size: size)
        let x = min(max(screen.midX - size.width / 2, screen.minX + 8),
                    max(screen.minX + 8, screen.maxX - size.width - 8))
        let y = screen.minY + 96
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func fadeOut() {
        guard let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
        })
    }
}
