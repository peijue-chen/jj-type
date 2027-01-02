//
//  SettingsSearchCatalog.swift
//  jj-type
//
//  Builds the settings search catalog by walking the LIVE page views instead of
//  a hand-maintained keyword list: a card, toggle or label added today is
//  searchable tomorrow without touching this file. AppKit-free ranking lives in
//  `SettingsSearch`; this is only the harvest step.
//

import AppKit

/// MainActor-isolated on purpose: it reads AppKit view state. The RANKING core
/// (`SettingsSearch`) stays `nonisolated` and pure so it is testable anywhere.
enum SettingsSearchCatalog {

    /// A page's identity, passed in by the window so the entry can name the
    /// jump target (`pageIndex` indexes the window's `specs` / `pages` arrays).
    struct Page {
        let index: Int
        let title: String
        let subtitle: String
        let view: NSView
    }

    static func entries(for pages: [Page]) -> [SettingsSearchEntry] {
        pages.map { page in
            var seen = Set<String>()
            var fields: [SettingsSearchField] = []
            append(into: &fields, seen: &seen, from: page.view)
            return SettingsSearchEntry(pageIndex: page.index,
                                       title: page.title,
                                       subtitle: page.subtitle,
                                       fields: fields)
        }
    }

    // MARK: - Walk

    /// Depth-first, but never into a scroll view or table: those hold reused
    /// cells whose text belongs to the user's data (providers, vaults, hotkey
    /// rows), not to the page's vocabulary, and their content at build time is
    /// stale or empty.
    private static func append(into fields: inout [SettingsSearchField],
                               seen: inout Set<String>,
                               from view: NSView) {
        if view is NSScrollView || view is NSTableView || view is NSCollectionView
            || view is NSText || view is NSSearchField || view is NSComboBox {
            return
        }

        if let button = view as? NSButton {
            add(buttonSearchText(for: button),
                kind: buttonLooksLikeToggle(button) ? .checkboxTitle : .caption,
                into: &fields, seen: &seen)
        } else if let label = view as? NSTextField, !label.isEditable, !label.isSelectable {
            if let kind = labelKind(for: label) {
                add(label.stringValue, kind: kind, into: &fields, seen: &seen)
            }
        }

        for child in view.subviews {
            append(into: &fields, seen: &seen, from: child)
        }
    }

    private static func add(_ raw: String?, kind: SettingsSearchFieldKind,
                            into fields: inout [SettingsSearchField], seen: inout Set<String>) {
        guard let raw else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isVocabulary(text), seen.insert(kind.rawValue + "|" + text).inserted else { return }
        fields.append(SettingsSearchField(kind: kind, text: text))
    }

    /// A push button's label is only worth indexing when it is short enough to
    /// read as an action name; some buttons carry whole sentences as their title.
    private static func buttonSearchText(for button: NSButton) -> String? {
        let title = button.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if buttonLooksLikeToggle(button) { return title.isEmpty ? nil : title }
        guard title.count <= 16 else { return nil }
        return title
    }

    /// Neither `NSButton.buttonType` nor the `.switch` / `.radio` bezel styles are
    /// exposed in this SDK, and a checkbox is not a subclass, so the distinction
    /// has to come from rendering: AppKit's checkbox/radio is an UNBORDERED button
    /// whose box is drawn by the cell (no `image`). A borderless image-less push
    /// button would be mis-ranked as a toggle — a ranking detail, never a crash.
    private static func buttonLooksLikeToggle(_ button: NSButton) -> Bool {
        !button.isBordered && button.image == nil
    }

    /// Classified from the Theme type scale (see `Theme.sectionTitle` / `body` /
    /// `caption`), because a harvested label carries no other role marker.
    private static func labelKind(for label: NSTextField) -> SettingsSearchFieldKind? {
        guard let font = label.font else { return .formLabel }
        // Monospaced text on a settings page is a value (a path, a hash, a URL),
        // never a control name — indexing it just floods short queries.
        if font.fontName.lowercased().contains("mono") { return nil }
        // Weight comes from NSFontManager because NSFont has no `fontWeight`
        // (that is UIKit); 5 is regular, 8+ reads as a heading.
        let weight = NSFontManager.shared.weight(of: font)
        let size = font.pointSize
        if size <= 12 { return .hint }
        if size >= 15 || weight >= 8 { return .sectionHeader }
        if label.alignment == .right { return .formLabel }
        return weight >= 6 ? .formLabel : .hint
    }

    /// Rejects dynamic content that only LOOKS like page text: version strings,
    /// file paths, sizes, counts, URLs.
    static func isVocabulary(_ text: String) -> Bool {
        if text.count < 2 { return false }
        if text.contains("://") { return false }
        if text.hasPrefix("/") && !text.contains(" ") { return false }
        if text.hasPrefix("~/") { return false }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return false }
        // A row made only of numbers plus a couple of ASCII units ("1.44.0 (121)",
        // "500 条") is data, not vocabulary.
        let cjk = letters.filter { isCJK($0) }
        if cjk.isEmpty && text.rangeOfCharacter(from: .whitespaces) == nil && text.count < 8 {
            return false
        }
        return true
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
    }
}
