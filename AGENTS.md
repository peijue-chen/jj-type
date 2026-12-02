# AGENTS.md — jj-type

Native macOS (AppKit) menu-bar app: AI-powered select-text translation + English
grammar correction via user-configured OpenAI-compatible endpoints.

## Project Facts

- **Platform:** macOS 14.0+ / Swift 5 language mode / AppKit (no SwiftUI, no storyboards — all UI programmatic)
- **App type:** LSUIElement menu-bar app (no Dock icon), Bundle ID `com.aigens.jj-type`, display name **JJType** (`CFBundleName`/`CFBundleDisplayName`; target/product stay `jj-type`)
- **Dependencies:** ZERO third-party. System frameworks only: AppKit, Carbon (global hotkeys), CoreGraphics (CGEvent synthetic ⌘C/⌘V), Security (Keychain), ServiceManagement (login item), URLSession, NaturalLanguage, ApplicationServices
- **Xcode project:** uses `PBXFileSystemSynchronizedRootGroup` — files dropped into `jj-type/` (any subfolder) are compiled automatically; **do NOT hand-register new sources in project.pbxproj**
- **Concurrency:** build sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` + `SWIFT_APPROACHABLE_CONCURRENCY = YES`. Everything defaults to MainActor; C callbacks (Carbon) must be `nonisolated` and hop via `MainActor.assumeIsolated`
- **Source layout** (2026-11 reorg): feature folders under `jj-type/` — `App/` (entry + AppDelegate), `Core/` (storage/hotkey/AI client), `Settings/` (settings window + recorder + Theme), `Translate/`, `Launcher/`, `ClipboardHistory/`, `ScreenCapture/` (14 files), `SelectionAction/`, `Tools/` (QR/eyedropper/keep-awake), `Permissions/`. `Info.plist`, `Assets.xcassets/`, `AppIcon.icns` stay at `jj-type/` root (the plist has a membership exception keyed to that path)
- **Design system:** `jj-type/Settings/Theme.swift` — shared type scale, `card()` grouped containers (System-Settings-style rounded cards, `updateLayer`-driven so light/dark both work), `IconTileView` (gradient SF-Symbol tiles), primary/secondary button factories. New UI MUST use Theme instead of hand-rolled colors
- **App icon:** generated, not drawn by hand — `build-support/make-icon.swift` renders `icon_1024.png` (indigo→violet squircle + "JJ" wordmark + yellow text cursor) via CoreGraphics; the `.iconset`/`.icns` are built from it (sips + iconutil into `jj-type/AppIcon.icns`). To change the icon, edit the script and regenerate — never hand-edit the PNGs

## Module Map

| File | Responsibility |
|------|----------------|
| `jj-type/Settings/Theme.swift` | Shared design system: type scale, `card()` grouped rounded containers, `IconTileView` gradient symbol tiles, primary (accent-filled) / secondary button factories, hint & form-label styles — the single source of visual truth. **`Theme.accent` is the app icon's violet and replaces `controlAccentColor` everywhere** (the system accent follows the user's macOS highlight color — blue by default — and looked foreign next to the indigo→violet icon); `Theme.accentDeep` is the icon's indigo end |
| `jj-type/App/AppDelegate.swift` | Status item menu (启动器 / 截图 / 取色 / 剪贴板历史 / 二维码 / 开发工具 / 防休眠 — every hotkey action is also reachable by click, `openColorPicker` is the picker's menu entry), hotkey wiring, capture → AI → panel pipeline; keep-awake menu section; clipboard-history toggle + QR generate/pin flows; AI quick-action execution (`runQuickAction`, latest-wins; **built-in 翻译 is ROUTED to the ⌥D window's LanguageRouter → PromptBuilder → {"corrected","translation"} pipeline — identical prompt/parse/retry, because the template pipeline broke on long selections**; all other actions run plain-text with `jsonMode: false`; 翻译 retries ONCE when `PromptBuilder.parse` fails — reasoning models occasionally reply a literal `{}` with the answer only in thinking, observed in ai.log) |
| `jj-type/Core/HotkeyManager.swift` | Carbon RegisterEventHotKey; `Hotkey` Codable (UserDefaults); built-in ids 1–9 (翻译 ⌥D / 纠正+翻译 ⌥E / 截图 ⌘⇧2 / 启动器 ⌥O / 剪贴板历史 ⌥V / 取色 ⌥P / 二维码 ⌥Q / 开发工具 ⌥J / 划词动作条 ⌥S) + launch-item slots 100–999; per-binding conflict reporting |
| `jj-type/Launcher/LaunchItem.swift` | `LaunchItem` model for the Alfred-style launcher (app / folder / file / URL), target resolution (bundle id first) and `NSWorkspace.open` |
| `jj-type/Launcher/SystemCommand.swift` | Alfred-style system rows (锁屏/睡眠/重启/关机/注销/清空废纸篓) with Latin aliases; lock = synthetic ⌃⌘Q CGEvent, sleep = `pmset sleepnow`, restart/shutdown/logout = NSAppleScript to System Events (needs the Automation grant; a -1743 surfaces a Chinese guide + deep link to the Automation pane), empty trash = Finder AppleScript **with a permission-free fallback**: activate Finder, pump the run loop until frontmost (≤1 s, then post ⇧⌥⌘⌫ kVK_Delete) — `~/.Trash` is TCC-protected (listing needs Full Disk Access), so DIRECT deletion is impossible; destructive ones confirm first; only matched on a NON-empty query |
| `jj-type/Launcher/FinderTerminal.swift` | go2shell-style "open terminal here" from the Finder toolbar: user ⌘-drags JJType.app into the toolbar; a click arrives as a raw `kAEReopenApplication` Apple event (running app — **`applicationShouldHandleReopen` is NOT delivered for this LSUIElement/no-window app, traced live: only the raw handler fires**) or the cold-launch tail of `applicationDidFinishLaunching`. **Automation grant prerequisite: `Info.plist` MUST carry `NSAppleEventsUsageDescription`, otherwise macOS silently denies every Apple event (-1743) and never even shows the prompt** — that missing key was the real reason every toolbar click failed. **Critical mechanic (traced live): the open/toolbar click ACTIVATES this LSUIElement app, so at handler time `frontmostApplication` is `com.aigens.jj-type` ITSELF, not Finder** — the toolbar gate therefore accepts Finder OR self (anything else = IDE/terminal launch, skip); known trade-off: Spotlight-opening the running app is API-identical to a toolbar click and also passes the gate. AppleScript resolves selection → front Finder window → desktop (desktop fallback fires ONLY on a resolved-but-empty result — no selection & no folder window, REOPEN-only; a script FAILURE never falls back, it toasts 「无法读取 Finder 位置」 instead, because a release build's own missing Finder Automation grant used to silently open the Desktop on EVERY click); a selected file opens its parent; double-click guard matches TWO exact paths — the bundle's container AND the bundle itself (a bundle selected in Finder resolves to the bundle, and the file→parent fix-up does not apply because a bundle IS a directory — the container-only check let a double click open a terminal at `/Applications/JJType.app`); both sides normalized through `standardizedFileURL` (`POSIX path of` appends a trailing slash to folders); the earlier `/Applications`-prefix block also ate legitimate "open a terminal in /Applications" clicks and stays gone; opens the preferred terminal via LaunchServices (`NSWorkspace.open` with the terminal's app URL — no terminal automation permission); `TerminalApp` bundle-id registry (Terminal/iTerm2/Warp/Ghostty/WezTerm/kitty/Alacritty, legacy `io.alacritty` probed, uninstalled preference falls back Terminal-first); 0.5 s debounce; -1743 → Automation guide window; ⌥-click on the toolbar icon opens settings on the 终端 tab. Every step goes through `FinderTerminal.note()` — this flow has no other feedback and a silent no-op is undebuggable; note() ALSO appends to `~/Library/Logs/JJType/finder-terminal.log` (256 KB rotation) because **a release build's NSLog does NOT reach the unified log (`log show` is empty for `[JJType] didFinishLaunching`) and its stderr is discarded** — do not diagnose this flow from `log show`. `ApplicationDelegate` logs the reopen event itself, so the log distinguishes "event never arrived" from "handler rejected it"; also **zsh's builtin `log` shadows `/usr/bin/log`** in toolchain shells |
| `jj-type/Core/TextCaptureService.swift` | Selected-text capture: AX (`kAXSelectedTextAttribute`, background queue + 1.2 s messaging timeout) first, and only for AX-unavailable apps the legacy pasteboard changeCount → synthetic ⌘C → bounded poll. `ClipboardPolicy` decides what that fallback may leave behind: `.keep` (explicit user command — hotkey / panel) vs `.restore` (PASSIVE selection-bar detection: a full `PasteboardSnapshot` of every item/type is taken BEFORE the synthetic ⌘C and written back afterwards — guarded by `count == previousCount + 1` plus identical content, so a write by anyone else during the window is never clobbered; the whole window is bracketed by `ClipboardHistoryService.beginTransientCapture()/endTransientCapture()` so neither the transient payload nor its restore is recorded). Do NOT drop that restore: without it every drag silently overwrote the user's clipboard, which surfaced as "my own ⌘C copies the wrong characters" |
| `jj-type/Tools/KeepAwakeService.swift` | 防休眠 session manager: `/usr/bin/caffeinate -d -i -s` child (indefinite by design — NO `-t` cap, user decision), 30 min / 1 h / 2 h timers, minute-level countdown tick, `terminationHandler` hops via `Task { @MainActor }` with a process-identity check (stale handlers from replaced sessions are ignored); `shutdown()` SIGTERMs + run-loop pumps at quit so no caffeinate orphan survives |
| `jj-type/ClipboardHistory/ClipboardHistoryService.swift` | Background clipboard recorder (0.5 s changeCount poll): text + PNG-normalized images only — concealed/transient markers (password managers) and file copies are skipped; own write-backs suppressed via changeCount snapshot; `beginTransientCapture()/endTransientCapture()` (depth-counted) silence the poller for passive selection captures, where a mere drag synthesizes ⌘C + restores it; persists to App Support (`index.json` + `<uuid>.png`, coalesced 0.3 s IO-queue writes, 500-entry FIFO with orphan-file reconcile at launch); `paste(entry:previousApp:)` writes + transient-marks + synthetic ⌘V (Accessibility-gated, copy-only + toast without it) |
| `jj-type/ClipboardHistory/ClipboardHistoryPanelController.swift` | Clipboard history panel on the launcher skeleton (non-activating HUD, 60 ms filter debounce, 250 ms coalesced resize, reused cells, outside-click dismiss): ⏎ paste-back into the app frontmost at open, ⌘⏎ copy-only + toast, thumbnails via the service's NSCache |
| `jj-type/SelectionAction/QuickAction.swift` | `QuickAction` model (built-ins 翻译/纠正/润色/改写 with fixed UUIDs, catalog order = ⌥D/⌥E pair first + `{text}` template — a template without the placeholder gets the text appended) + `QuickActionCatalog.builtInIds` / `translateActionID`; the persisted `aiActions` list INCLUDES the seeded built-ins (editable prompts, deletable only for customs; upgrades slot a NEW built-in into its catalog position instead of the front, keeping user edits) — the 翻译 entry's stored prompt is informational: routing goes through the shared pipeline |
| `jj-type/SelectionAction/SelectionActionBarController.swift` | PopClip-style selection bar: global mouseDown records the drag origin (BOTH endpoints via `NSEvent.mouseLocation` — `locationInWindow` is window-relative in global monitors), mouseUp ≥12 pt away runs the FULL capture chain (AX-first + synthetic-⌘C fallback — browsers/Electron lack kAXSelectedTextAttribute, AX-only peeked worked in Xcode alone) **with `clipboardPolicy: .restore`: watching every drag is passive and must leave the pasteboard byte-identical** → a non-activating chip bar under the cursor, flipping ABOVE the selection when the bottom of the visible frame is too close (every quick action / 二维码 — the 复制 chip was removed 2026-11-05: the selection already lives in the source app's clipboard); every chip dismisses the bar before running its action; any outside mouseDown, Esc, or a new selection dismisses it; `setEnabled` installs/removes the monitors (settings toggle, default ON; missing AX grant surfaces the guide at launch); `showForCurrentSelection(at:)` is the explicit hotkey path (⌥S, `clipboardPolicy: .keep`, no toast-free failures) and works even with the toggle off; the leading 朗读 chip is the ONE chip that does not dismiss the bar (a second click stops the voice — the bar is the only stop control while visible); the settings checkbox 「快捷键直接翻译」 (`SettingsStore.selectionBarDirectTranslate`, default OFF) makes AppDelegate's `runSelectionBarFlow` skip this controller entirely and run the built-in 翻译 action on the captured selection (`runDirectTranslateFlow`) |
| `jj-type/Tools/EyedropperController.swift` | ⌥P screen color picker: loupe panel OFFSET from the cursor (clicks never hit the loupe), 13×13 pt `CGDisplayCreateImage` samples drawn nearest-neighbour with a cell grid + center crosshair; THREE-layer cursor tracking — global mouseMoved monitor + local monitor (own-window moves bypass the global stream) + 30 fps poll (>0.25 pt delta guard, the catch-all for apps with their own event taps); Space toggles HEX/rgb(), ⏎/click copies + CaptureToast + history (12, UserDefaults, clickable swatches); AppKit↔CG coordinates flip per screen |
| `jj-type/Tools/QRService.swift` | QR generation (`CIFilter.qrCodeGenerator`, correction M, 10 px/module CIContext render — crisp when pinned) + `nonisolated recognizeQR` (Vision `.qr`); generation pins a floating PinWindow (drag / right-click copy-save), toolbar recognition runs on the COMPOSITED selection (unlike OCR's untouched base) and offers 打开网址 for a single http(s) payload |
| `jj-type/Tools/QRWindowController.swift` | ⌥Q dedicated QR window (TranslationWindow skeleton: persisted frame, Esc/⌘W close the window only): type-to-generate (0.3 s debounce) with save-PNG (NSSavePanel) / copy-image, plus decode-from-clipboard (detached Vision, red-status errors, 打开网址 gated to single http(s) payload) |
| `jj-type/Tools/DevToolWindowController.swift` | ⌥J developer tool window (Theme cards, mono in/out): JSON pretty (key order preserved, fragments allowed) / minify, Base64 encode/decode, URI encode/decode with JS encodeURIComponent semantics (only `A-Za-z0-9-_.!~*'()` unreserved); JSON→string escapes the minified JSON into one quoted JSON string literal, string→JSON unescapes a quoted literal OR a bare escaped body (raw newlines/tabs tolerated); JSON results render as a collapsible NSOutlineView tree (`JSONNode.children` builds wrappers LAZILY per branch — folded branches allocate nothing; root-only auto-expand; type-tinted rows; 全部展开/折叠 buttons; right-click menu = 复制值 / 复制子树 JSON / 复制键) with a 树形/文本 switch; the window is `.floating` + canJoinAllSpaces and the ⌥J toggle RAISES a buried window (closes only when it is the key window); `closeAndRelease()` (Esc/⌘W/⌥J toggle) AND `windowWillClose` (red close button, deferred onClosed) clear texts + tree + prettyText, then `onClosed` makes AppDelegate drop the whole controller — a huge JSON never survives a closed window |
| `jj-type/Cleaner/CleanerWindowController.swift` (+ `CleanerUI` / `CleanerPages` / 5 page files) | ⌥C CleanMyMac-style cleaner window (980×640, `.normal` level — `.floating` floated above EVERY other app window and felt intrusive; canJoinAllSpaces, persisted frame, `onClosed` drops the controller and cancels scans): sidebar (SettingsSidebarRowView) + 智能清理 / 大文件 / 应用卸载 / 隐私 / 废纸篓. Shared footer: selected size, throttled progress, cancel/primary button; destructive actions always go through a confirmation sheet listing count, size and policy. Sidebar has a brand header, per-category gradient tiles and a bottom disk-capacity bar; the body is an NSScrollView whose document view MUST be flipped (`CleanerFlippedContainer`) — a non-flipped one pins a short page to the clip view's BOTTOM and leaves the window half blank — and every body view is pinned to `contentWidth`, never `pageWidth`. Scans and deletes run in `Task.detached` via `CleanerBasePage.runScan/runDelete` — the progress hook is created OUTSIDE the detached task (a @MainActor default inside it traps at runtime) and hops with `Task { @MainActor }`, never `assumeIsolated`. `[weak self]` must be copied into a local (`weak var page = self`) or Swift 6 rejects the concurrently-executing access |
| `jj-type/Cleaner/CleanerScanner.swift` | nonisolated read-only scans. **`getattrlistbulk` is GONE — do not bring it back**: its NAME field is 8-byte back-patched on macOS 26, and every offset guess produced garbage (the "scan finished, 0 files" bug). Everything now goes through `FileManager`. **`enumerator(at:includingPropertiesForKeys:)` yields NSURL, NOT String** — a `as? String` cast silently skips every entry, which made every directory size 0 (a 723 MB `.app` showing "4 KB", and big cache folders being dropped from 智能清理). `allocatedSize` therefore decodes `for case let child as URL` and reads `resourceValues` once per entry (3x faster than `fileExists` + `attributesOfItem`, and it reports allocated size). `childItems` and `scanApplications` collect the list first, compute sizes with `DispatchQueue.concurrentPerform` (serial /Applications took 10 s, parallel ~3.5 s on an SSD), then assemble + emit progress serially. **`scanApplications` sizes app bundles AND their leftovers as ONE flat job list**: sizing the leftovers inside the per-app iteration made a single 20 GB app bound the wall clock, and walking `~/Library/Application Support/<bid>` serially measured 25.8 s (the whole page took ~40 s and looked hung) — flat jobs bring it to ~5 s. The progress emitter is NOT Sendable, so it is only called from the serial phases, never from inside `concurrentPerform` — measures again before assuming a "faster" module-level walk helps, it did not (fdopendir / two-level fan-out both measured slower or equal at this thread count). Bounded min-heap keeps the top 1000 by size; progress throttled to 10 Hz; `Task.isCancelled` checked in every loop; `~/.Trash`, `~/Library/Caches`, `~/Library/Logs`, DerivedData, `CoreSimulator/Caches` and MobileSync excluded so nothing is counted twice; `*.app` entries that are aliases or symlinks are skipped. Apps are matched by bundle id only (Application Support / Caches / Preferences / Logs / Saved State / Containers / LaunchAgents / HTTPStorages / WebKit); privacy covers Safari (History.db, needs FDA) + Chromium profiles (Cache / Code Cache / GPUCache) + Firefox (places.sqlite / cache2), history never pre-selected |
| `jj-type/Cleaner/CleanerSafety.swift` | deletion guard re-run on EVERY url right before removal: allowed roots only (`~`, `/Applications`, `~/Applications`), protected exact paths (`/`, `/System`, `/usr`, `/Library`, the home dir itself, `~/Library`, Documents/Desktop/Downloads/Pictures/Movies/Music, browser roots, `~/.Trash`, our own prefs) and protected subtrees (Mail/Messages/Keychains/Mobile Documents/CloudStorage/Group Containers/AddressBook); rejects symlinks (also resolved-ancestry), `..`, shallow depth; `normalizedSelection` drops children of already-selected parents. `allowSensitive` exists ONLY for browser profile files, and never bypasses the exact/symlink guards |
| `jj-type/Cleaner/CleanerAIAdvice.swift` + `CleanerAIService.swift` | "is this safe to delete?" — the verdict enum (`safe/caution/keep`) and the on-demand AI call. ONE request per inspected item (nothing is precomputed for a scan), plain `AIClient.complete(jsonMode: true)` with file metadata only (name, path, size, policy, last-used); the reply is parsed by a brace-matching extractor that tolerates prose/fences, and an unknown `level` degrades to `.caution` so a weird answer can never silently approve a delete. `keep` makes the page UNCHECK the row. Answers are cached per path (200 entries). No provider configured → the panel says where to configure it; a failed call → explicit retry hint |
| `jj-type/Cleaner/CleanerUI.swift` | shared visuals: `CleanerFormat` (KB-level sizes, `~` paths, relative dates — ONE shared `DateFormatter`), `CleanerIcons` (NSWorkspace Finder icons + SF-Symbol fallback, NSCache), `CleanerDetailPanel` (click a row → size/policy/last-used/path + 在 Finder 中显示/打开 + AI advice), `CleanerGroupCard` (gradient tile, count badge, tri-state checkbox, expandable rows — small groups start expanded), `CleanerItemRow`/`CleanerConfirm`/result banner/warning card/`CleanerDiskUsageView`. Rows override `hitTest` so a click on a LABEL still opens the detail panel (labels swallow mouseDown otherwise) and forward `scrollWheel` so they never eat a two-finger scroll. A CHECKBOX NEVER PAINTS A HOVER BACKGROUND: two-finger scrolling slides rows under a stationary cursor and the old hover tint read as "scrolling selects items" — rows only colour on a real checked state. Every expanded group starts with a 全选/取消全选 row wired to the header tri-state. **A checkbox click must NOT rebuild the row stack** (`setItemSelected` / `setAllSelected` update the affected rows in place) — rebuilding on every click re-created rows under the cursor mid-scroll, which surfaced as "scrolling by itself selected an item" |
| `jj-type/Cleaner/CleanerService.swift` | execution: `.direct` = `removeItem`, `.trash` = `trashItem` (reversible); per-item failures are collected instead of aborting the batch; empty-trash falls back to a Finder AppleScript on TCC denial and surfaces the Automation guide on -1743; results summarised (counts, bytes, freed bytes) and written to `cleaner.log` |
| `jj-type/Core/LanguageRouter.swift` | 4-way detection (english/chinese/mixed/other; CJK+Latin scan + NLLanguageRecognizer) + `TranslateMode` |
| `jj-type/Core/AIClient.swift` | OpenAI-compatible `{baseURL}/chat/completions`, 30 s, non-streaming, Codable models; `complete(..., jsonMode:)` — JSON mode (default) forces `response_format: json_object` + 400-fallback and recovers the LAST valid JSON from reasoning_content; plain mode (`jsonMode: false`, quick actions) sends no response_format and recovers the cleaned plain answer from reasoning_content when content is empty; every request/result/error line lands in ai.log via `DiagnosticLog` |
| `jj-type/Core/DiagnosticLog.swift` | File diagnostics for the AI pipeline → `~/Library/Logs/JJType/ai.log` (append + 256 KB rotation; NSLog kept for Xcode runs). Same reason as FinderTerminal.note(): a release build's NSLog is invisible, and the 12:25 ai.log trace is what pinned the `{}`-reply retry and proved the loading-hang report was build/source mismatch |
| `jj-type/Core/PromptBuilder.swift` | English JSON-contract prompts (4-way language branch) + robust `{"corrected","translation"}` extraction; `extractPlainText` (quick actions) unwraps weak-model JSON wrappers — single-entry objects by value/key, multi-entry ONLY via a known answer key (no shape guessing, so rewriting a JSON snippet is never mangled). **`.translate` on an ENGLISH source is spelling-only repair** (Google-Translate-style "did you mean"): the model fixes misspelled words into `corrected` and leaves it `""` when nothing was wrong — deliberately NOT grammar/style rewriting, which stays `.correctAndTranslate` (⌥E) |
| `jj-type/Core/KeychainStore.swift` | API keys (service `com.aigens.jj-type.provider`, account = provider UUID) |
| `jj-type/Core/InputSourceKeeper.swift` | Keeps a **user-chosen** input source selected when macOS falls back to ABC on app switches. Carbon TIS only — no polling: observes `NSWorkspace.didActivateApplicationNotification` (correct on app switch) and the `kTISNotifySelectedInputSourceChanged` distributed notification (correct always, in `.always` mode). Two modes: `.onAppSwitch` (default, leaves manual switches inside one app alone) and `.always`. Target is `targetID` (persisted in `jjtype.inputSourceKeeper.target`); `nil` = auto, which falls back to Sogou so existing users keep working. `selectableSources()` feeds the settings popup and the menu radio list. **Inert unless the target is actually installed AND enabled** — `detectStatus(targetID:)` returns `.notInstalled` / `.installedButDisabled` / `.ready`, and the settings page + menu disable the toggle when not ready. `correctNow()` skips when the current source is already the target (`isSameSource` matches parent + child mode IDs). Guarded by a 1 s cooldown + `isCorrecting` flag so the correction cannot re-enter through its own notification; app-switch corrections wait for the source to settle (`appSwitchDelay` 0.3 s, restarted on every source change) because switching mid-restoration leaves the IME without a valid client (Shift stops working). |
| `jj-type/Core/SettingsStore.swift` | Providers/active/hotkeys in UserDefaults (`jjtype.*` keys) |
| `jj-type/Core/LaunchAtLoginService.swift` | 开机自启 via `SMAppService.mainApp` (ServiceManagement, macOS 13+). **The system status is the single source of truth — no UserDefaults mirror**, or the checkbox drifts from 系统设置 → 通用 → 登录项 after the user flips it there; `state` maps `.enabled/.notRegistered/.requiresApproval/.notFound` to the four UI states, `setEnabled(_:)` rethrows the underlying `SMAppService` error (unsigned / translocated bundle) so the page can show it verbatim, `openSystemSettings()` deep-links to the Login Items pane (the only way out of `.requiresApproval`), `isInApplicationsFolder` drives the "登录项会指向当前目录" warning (builds run from `apps/<stamp>/`) |
| `jj-type/Translate/ResultPanelController.swift` | Reused non-activating floating panel: loading/error/result, replace/copy; positioning is right-and-below the selection but **FLIPS ABOVE it when the bottom of the visible frame is too close** (clamping to the screen bottom instead would cover the text and park the panel in the Dock strip) and `refit()` re-clamps the top when the height grows after a result arrives; `sourceText` (set by AppDelegate) drives the 朗读原文 speaker + its IPA label — the row keeps a constant height (the button is always present) so a late phonetic result never resizes the panel; `dismiss()` stops speech (the panel is the only stop control) |
| `jj-type/Translate/TranslationWindowController.swift` | ⌥+D input-window mode (Bob/Easydict-style): prefill-or-type, Enter/Esc equivalents, auto-copy; card headers carry a speaker per side (输入 / 译文) plus the input's IPA label — `inputTextView.delegate` drives a 0.25 s debounced lookup, while programmatic writes (prefill / clear / restore) call `updateInputPhonetic(debounced: false)` because they bypass the delegate; closing the window stops speech. **Spelling-correction row** under the input card (`拼写已纠正 <fixed> [应用]`): shown only when the model returned a genuine fix — suppressed when `corrected` equals the source or the translation — and NON-destructive (the input is replaced only on 应用; typing drops the row). The row grows the window programmatically, so `saveFrame()` persists the BASE height (minus `correctedRowHeight`) or every launch would reopen with a stale extra row |
| `jj-type/Core/SpeechService.swift` | Shared `AVSpeechSynthesizer` for every speaker button: `toggle(_:)` = same text stops / other text replaces, voice picked from `LanguageRouter.detect` (en-US / zh-CN / system default), single words read at 0.45 rate; delegate callbacks are `nonisolated` + `Task { @MainActor }` and `finish()` compares the utterance text so a late `didCancel` from a REPLACED utterance cannot clear the new one's state; posts `.jjTypeSpeechStateChanged` so all surfaces flip speaker ↔ stop glyphs |
| `jj-type/Core/PhoneticService.swift` | Offline IPA for a single English word via `DCSCopyTextDefinition` (CoreServices → DictionaryServices, no network/permission/AI): serial queue + 256-entry cache (misses cached as ""), `isSingleEnglishWord` gate, and two guards that matter — the entry must START with the queried word (the user's dictionary order resolves `run` to the Chinese headword 瞤 rún) and the `\|…\|` group must contain non-ASCII scalars; formats the first BrE + first AmE reading as `英 [x] · 美 [y]` (plain 英/美 labels, not the dictionary's BrE/AmE tags) |
| `jj-type/Launcher/LauncherWindowController.swift` | ⌥+O Alfred-style launcher: borderless **non-activating** panel (`canBecomeKey` override, `orderFrontRegardless` — `orderFront` is a no-op while the app is inactive), **debounced** live filter (60 ms coalescing, pre-lower-cased keys + word initials, top-60 results, reused `LauncherCell`s, cached icons) over launch items **and installed apps**, search badge at the right of the input, ↑↓/⏎/esc via the field editor's command selectors, direct path/URL row and a Google-search fallback row (opens in the DEFAULT browser); the panel resize is coalesced separately (250 ms) because resizing a `.behindWindow` HUD re-blurs the desktop; the index is re-read on every open but only rebuilt when the canonical app paths changed, and configured items are deduped against the index by **resolved** path |
| `jj-type/Launcher/AppIndex.swift` | `nonisolated` scan of `/Applications`, `/System/Applications` (+ Utilities), `/System/Cryptexes/App/System/Applications` and `~/Applications`, one nesting level deep, deduped by resolved path (also exposed as `DiscoveredApp.canonicalPath`), cached with a 5-minute TTL so a newly installed app shows up without a relaunch; uses the **string** listing API (the URL one silently drops symlinks — Safari is a symlink into the cryptex); never runs on the main actor |
| `jj-type/App/main.swift` | Explicit entry point — the `@main` AppKit bootstrap is broken on this macOS 26 beta toolchain; do not switch back |
| `jj-type/Settings/SettingsWindowController.swift` | System-Settings-shaped settings (`通用` / `AI 服务` / `快捷键` / `快捷启动` / `终端` / `截图` / `划词动作`; 通用 = 开机自启 checkbox whose state is re-read from `LaunchAtLoginService` on every page entry AND on `didBecomeKey` — the user may have changed it in System Settings — with a red error line + 「打开登录项设置」 deep link when registration fails or the item needs approval; `specs` and `pages` are index-paired, so a new page must be inserted in BOTH and the landing page is looked up by title): translucent **sidebar** with tinted IconTile rows + one **card-based page** per section (Theme.card), page title/subtitle swap on selection, window re-fits on page switch; provider CRUD + connection test + hotkey customization (7 built-in rows) + launch-item CRUD + capture folder/format + preferred terminal (`selectTerminalSection` lands ⌥-toolbar-clicks on that page) + 划词动作 page (selection-bar toggle, quick-action editor bound by `editingAIActionId` — built-ins editable but not deletable, form hidden until 新建/selection —, clear clipboard history); ALL three edit forms (providers / launch / actions) start hidden and appear on 新建 or row selection; the launch form is bound by **item id** (`editingLaunchId`) and that binding must never be dropped by a table selection notification; built-in hotkey conflicts are also checked against launch items; deleting a provider asks first (the Keychain key goes with it); shared footer shows the bundle version; list rows are the shared `SettingsListCell` (two-line + optional 使用中 badge) |
| `jj-type/Settings/HotkeyRecorderView.swift` | Keyboard capture field for hotkey rebinding; stores ONLY ⌘/⌥/⌃/⇧ (CapsLock / Fn / numericPad would make two identical combos compare unequal and defeat conflict detection) |
| `jj-type/Permissions/AccessibilityPermission.swift` | AXIsProcessTrusted + first-run guidance window |
| `jj-type/Permissions/AutomationPermission.swift` | Automation (Apple Events) probe + Chinese guide window; NO preflight API exists for Apple Events, so `AutomationPermission.verify(target)` sends a benign `get name` event — the first undecided probe IS the request (native prompt), denied/undecided = error; targets = Finder (empty trash, Finder-toolbar terminal) and System Events (restart/shutdown/logout), each with its own status row; guide has 打开系统设置 deep link + 验证权限 (⏎) and documents the Xcode-attribution gotcha (debug runs record the TCC grant under Xcode, not JJType — no auto-skip on show since any check may prompt) |
| `jj-type/ScreenCapture/ScreenCapturePermission.swift` | Screen Recording TCC (CGPreflight/CGRequest), settings pane, relaunch helper + guidance window |
| `jj-type/ScreenCapture/ScreenCaptureService.swift` | `nonisolated`: freezes every display via `SCScreenshotManager` (macOS 14+), crops/composites the selection |
| `jj-type/ScreenCapture/WindowSnapshot.swift` | `CGWindowListCopyWindowInfo` geometry (CG top-left → AppKit bottom-left) for window hover highlight |
| `jj-type/ScreenCapture/CaptureOverlayController.swift` | Capture session orchestration: permission, freeze, overlays, authoritative global selection, toolbar, focus restore |
| `jj-type/ScreenCapture/CaptureOverlayWindow.swift` | Borderless `.screenSaver`-level panel per display (can become key, joins all Spaces) |
| `jj-type/ScreenCapture/CaptureOverlayView.swift` | Frozen frame + dim mask + selection/handles + window hover + mouse/keyboard (no magnifier: it read as a dark blob chasing the cursor) |
| `jj-type/ScreenCapture/SelectionHandle.swift` | 8 handles: hit testing, resize/normalize/clamp geometry |
| `jj-type/ScreenCapture/CaptureToolbarController.swift` | Floating toolbar next to the selection: 9 annotation tools, undo/redo, colour + width row, tool option row (font + size for text, alpha for highlighter), recognize / pin / save / copy / close, own hover hints, edge avoidance |
| `jj-type/ScreenCapture/CaptureExporter.swift` | PNG/JPEG write to `~/Pictures/JJType/` + pasteboard copy |
| `jj-type/ScreenCapture/AnnotationTool.swift` | 9 tools, fixed 6-colour palette, 3 widths, `AnnotationItem` + eraser hit testing (global points) |
| `jj-type/ScreenCapture/AnnotationPainter.swift` | Shared CGContext/CoreText painter (view + exporter), mosaic generator, `AnnotationRenderer.compose` |
| `jj-type/ScreenCapture/TextRecognizer.swift` | `nonisolated` Vision OCR (revision 3, zh-Hans/zh-Hant + en-US, small-crop upscale, fragment dedupe, row order) |
| `jj-type/ScreenCapture/PinWindowController.swift` | Pinned window above the capture overlay: draggable, click-through while capturing, right-click menu (copy / save / close), close via button or Esc (NOT double-click) |
| `jj-type/ScreenCapture/CaptureToast.swift` | Reused HUD panel for capture feedback (OCR done, copied, pinned); never key, never eats clicks, self-dismissing |

## Build Commands

```bash
# Debug (shared scheme lives in jj-type.xcodeproj/xcshareddata/)
xcodebuild -project jj-type.xcodeproj -scheme jj-type -configuration Debug build

# Release + timestamped app copy → apps/JJType-<timestamp>.app (uses ./build derived data)
# build-release.sh produces a UNIVERSAL binary (x86_64 + arm64) via script-only ARCHS
# overrides — pbxproj stays host-arch so Xcode dev builds remain fast.
./build-release.sh

# Same build with the raw, unfiltered xcodebuild log (thousands of lines)
VERBOSE=1 ./build-release.sh
```

`build-release.sh` prints a readable log by default (version banner, per-arch
compile progress, signing, warnings/errors, elapsed time, product path) — never
`-quiet`, which makes a successful build look like nothing happened. Keep the
`-destination 'generic/platform=macOS'` flag: without it the universal build
spews "multiple matching destinations".

Signing: `CODE_SIGN_STYLE = Automatic` + `CODE_SIGN_IDENTITY = "Apple Development"`
+ personal `DEVELOPMENT_TEAM = 36RXHYW79N` (requires that team's certificate on
the machine). Publish/notarization is pending a channel decision — do not
switch back to ad-hoc `-` without user approval. Runtime verification (hotkeys,
synthetic ⌘C/⌘V, panel placement) requires a real GUI session with the
Accessibility permission granted to the built app.

Screenshot capture needs a SECOND, independent TCC grant — **Screen Recording**
(`Privacy_ScreenCapture`). macOS only applies a fresh grant at process launch, so
after authorizing the user must relaunch the app (the guide window offers a
button for exactly that). Never fall back to `CGWindowListCreateImage`.

## App Icon

- Ships as `jj-type/AppIcon.icns` referenced via `CFBundleIconFile` in Info.plist
  (source PNG + generated sizes under `build-support/`).
- The asset-catalog route (AppIcon.appiconset single-size) is NOT used: this
  Xcode 26.1 actool rejects every documented single-size Contents.json variant
  with "unassigned child". If migrating back, verify in Xcode GUI first.
- Menu bar icon: SF Symbol (`translate`), `isTemplate = true` (adapts to
  light/dark menu bar).

## Conventions

- **Comments in English; UI text in Chinese** (user-facing strings, error messages).
- **Secrets never in code or UserDefaults** — API keys live in Keychain only.
  `mode.json` at the repo root is a local reference file; never commit it, never
  copy its key anywhere.
- **Screenshot rules:** the overlay session owns the selection in AppKit *global*
  coordinates (bottom-left origin) and only converts at the capture boundary;
  screen freeze / crop / export must stay `nonisolated` (never on the main actor);
  every repaint is a dirty rect (`setNeedsDisplay(_:)`), never the whole 5K
  overlay. There is intentionally **no magnifier** — a 6x loupe beside the cursor
  reads as a dark blob chasing the pointer, and the dim mask alone has to carry
  the focus (only the selection is bright).
- **Window levels:** overlay = `.screenSaverWindow`, pin = +1, toolbar = +2,
  hint = +3, toast = +4. The toolbar MUST stay above the overlay: at the same
  level a canvas click raises the full-screen overlay and the toolbar vanishes
  behind it. Pins stay above the overlay so a new capture still shows them; they
  set `ignoresMouseEvents` for the duration of a session, and the capture service
  re-includes their window IDs through `exceptingWindows`. A pin drops to
  `.floating` while its right-click menu is up — a pop-up menu is level 101 and
  would otherwise render *under* the pin.
- **Feedback rules:** capture actions are never silent. OCR (success and
  no-text), copy and pin go through `CaptureToast`; only real errors use `NSAlert`.
  Double-click inside the selection = copy **and save** + close ("keep the shot")
  **with any tool active** (`Action.copyAndSave`: pasteboard via
  `CaptureExporter.copyToPasteboard`, file via `onFinish(image, copied: true)`,
  and the save handler emits ONE toast for both — never a "已复制" toast that is
  immediately overwritten). A pending inline text edit is committed first, a
  half-drawn stroke is dropped; a double click must never dismiss a pin.
  Save failures distinguish the two paths ("已复制，但保存截图失败"). A pin's
  right-click menu offers copy / save / close (right-click never closes it).
- **Annotation rules:** annotations also store *global* points and live in
  `CaptureOverlayController` (views only read them); drawing goes through the one
  `AnnotationPainter` path so the overlay and the exported bitmap can never
  diverge; flattening (`AnnotationRenderer.compose`) runs in a detached task;
  once an annotation exists the selection is locked (no move/resize/nudge). Text
  keeps its own `fontName` / `fontSize` (independent from the stroke widths, so a
  40 pt label is not tied to the 7 pt pen) and the highlighter keeps its own
  `alpha` (5 %–100 %); both are stored per item so undo/redo and export never
  diverge. The inline text editor draws **no box and no fill** — only the glyphs
  and a caret in the chosen colour — and `applyStyleToTextEditor` must push every
  colour / font / size change into the live field editor (caret, existing text and
  `typingAttributes`) immediately; the field editor's `drawsBackground` must stay
  false or an opaque box covers the screenshot, and `endTextEditing` must restore
  `drawsBackground` / `backgroundColor` / `insertionPointColor` (the field editor
  is shared app-wide). While the field editor is first responder, ⌘C / ⌘S / ⌘Z
  belong to it: `CaptureOverlayWindow.performKeyEquivalent` bails out for an
  `NSTextView` first responder, otherwise ⌘C would copy the screenshot, close the
  session and silently drop the half-typed annotation. Annotation dirty rects use
  the **measured** text width (`AnnotationPainter.measuredWidth`), never a
  per-character estimate — CJK glyphs are a full em wide.
- **OCR rules:** Vision must run off the main actor; OCR uses the *unannotated*
  crop, and the recognized text goes straight to the pasteboard + toast (no
  result panel). Keep the accuracy aids: upscale small crops (≤ 640 px shortest
  side, max 3x), newest revision, `.accurate`, language list filtered by runtime
  support, duplicate-fragment removal, and row clustering with CJK-aware spacing.
  Do not merge rows into paragraphs — it corrupts form labels and table rows.
- **Performance rules:** reuse the result panel (never re-create windows); polling
  must be bounded (interval + deadline) and NSPasteboard reads stay on the main
  queue (main-thread-affine API) via async ticks — never block the main thread;
  cancel superseded Tasks (latest-wins); single shared static URLSession
  (`AIClient.session`); write UserDefaults only on change; mosaic pixelation of a
  frozen frame runs in a detached task (picking the tool must not block the UI).
- **Implicitly-unwrapped optionals (`!`)** are forbidden in production paths.
  Exception: the NSWindowController convenience-init bootstrap pattern
  (`SettingsWindowController.store`) — assigned before first use, documented.
- **Privacy note (known trade-off):** while the result panel is visible, a global
  keyDown monitor runs to support Esc dismissal without focus. It is removed on
  dismiss and never logs or forwards events. Do not extend its scope.
- **NEVER `git commit` / `git push`** — the user commits manually.
- Commit message convention (when the user asks to commit):
  `<type>(<scope>): <subject>` — English, imperative, ≤72 chars.

## Versioning & Changelog

**Every code change ships with a version bump AND a `CHANGELOG.md` entry.**
Do not bundle an unversioned fix into a later release.

- **Version is three numbers, `MAJOR.MINOR.PATCH`** (never `1.0`):
  - `PATCH` +1 — bug fix / refactor, no user-visible behavior change
  - `MINOR` +1 — new feature or user-visible behavior change (PATCH back to 0)
  - `MAJOR` +1 — incompatible change / milestone release
- **Where the version lives** (change both, they must agree):
  `MARKETING_VERSION` (Debug + Release in `project.pbxproj`) and
  `CURRENT_PROJECT_VERSION` (build number, +1 on every release). `Info.plist`
  references them as `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)` —
  never hard-code a version string in Swift; read it from the bundle
  (`SettingsWindowController.versionText` renders `JJType 1.1.0 (2)`).
- **`CHANGELOG.md`** is the human-readable "what changed": newest release on
  top, `## [x.y.z] — YYYY-MM-DD`, grouped as `Added` / `Changed` / `Fixed` /
  `Removed`. Write what the user sees (Chinese, like the UI), not the diff.
- **Procedure for any task that changes behavior:** pick the bump → update
  `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` → add the CHANGELOG section →
  build → done. A CHANGELOG entry without the matching build-setting change (or
  the reverse) is a defect.

<!-- OPENWIKI:START -->

## OpenWiki

This repository uses OpenWiki for recurring code documentation. Start with `openwiki/quickstart.md`, then follow its links to architecture, workflows, domain concepts, operations, integrations, testing guidance, and source maps.

The scheduled OpenWiki GitHub Actions workflow refreshes the repository wiki. Do not hand-edit generated OpenWiki pages unless explicitly asked; prefer updating source code/docs and letting OpenWiki regenerate.

<!-- OPENWIKI:END -->
