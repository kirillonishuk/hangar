import AppKit
import GhosttyBridge
import SwiftUI
import Workspace

/// Settings → Appearance (HD-085, HD-108, HD-109, editor-theme.html): the app theme tiles, each carrying its editor theme;
/// then the editor: «Как у темы / Своя», «Цвета» (the preview pinned above the list while the list scrolls) and the
/// editor's options. Everything fits the window's minimum width.
extension SettingsView {
    var appearance: some View {
        let ed = model.editorTheme
        return VStack(alignment: .leading, spacing: Theme.settingsSectionGap) {
            CardSection(title: L10n.themeTitle, card: false) {
                HStack(alignment: .top, spacing: Theme.themeTileGap) {
                    ForEach(AppTheme.allCases, id: \.self) { theme in
                        AppThemeTile(theme: theme, selected: Theme.current == theme) { save { try app.setTheme(theme) } }
                    }
                }
            }
            .id(AppearanceAnchor.theme)
            // A group header like «Тема» and «Цвета» (§3.18), not a second page title.
            CardSection(title: L10n.editor, card: false) { editorThemeCard(ed) }.id(AppearanceAnchor.editor)
            editorColors(ed).id(AppearanceAnchor.colors)
            editorFont.id(AppearanceAnchor.font)
            terminalFont
            editorIndent.id(AppearanceAnchor.indent)
            editorView.id(AppearanceAnchor.view)
        }
        .sheet(isPresented: Binding(get: { ed.pendingReplace != nil }, set: { if !$0 { ed.cancelReplace() } })) {
            ConfirmSheet(message: L10n.s(.edReplaceTitle),
                         info: L10n.f(.edReplaceInfo, EditorSettingsModel.name(app.config.editorCustomBase),
                                      EditorSettingsModel.name(app.config.editorBase)),
                         button: L10n.s(.edReplace), onConfirm: { _ in ed.confirmReplace() }, onCancel: { ed.cancelReplace() })
        }
    }

    private var options: EditorOptions { app.config.editorOptions }

    /// HD-165: the long page stays one page (HD-109); its group names in the header jump to the group.
    func appearanceAnchors(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 0) {
            ForEach(AppearanceAnchor.allCases, id: \.self) { anchor in
                Button(anchor.title) { proxy.scrollTo(anchor, anchor: .top) }
                    .buttonStyle(.hangar(.plain, .small))
                    .fixedSize()
            }
        }
        #if DEBUG
        .onAppear { debugAppearanceJump = { proxy.scrollTo($0, anchor: .top) } }
        #endif
    }

    // MARK: Editor theme

    /// «Как у темы / Своя», «Сбросить всё» when «Своя» has changes, and what the editor shows (two lines of room, so
    /// switching never moves the page).
    private func editorThemeCard(_ ed: EditorSettingsModel) -> some View {
        let config = app.config
        let follows = config.editorPalette == .theme
        let base = EditorSettingsModel.name(config.editorBase)
        let changes = config.editorPalette == .custom ? config.editorColors.count : 0
        let text = follows ? L10n.f(.edHintTheme, base, AppThemeTile.name(config.theme))
            : changes > 0 ? L10n.f(.edHintCustom, changes, base) : L10n.f(.edHintCustomSame, base)
        return VStack(alignment: .leading, spacing: Theme.settingsHeaderGap) {
            HStack(spacing: Theme.cardRowGap) {
                Segmented(selection: follows, options: [(true, L10n.s(.edAsTheme)), (false, L10n.s(.edCustom))]) { ed.follow($0) }
                Spacer(minLength: 0)
                if changes > 0 {
                    Button { ed.reset(nil) } label: { ActionLabel(title: L10n.s(.edResetAll), icon: .restore) }
                        .buttonStyle(.hangar(.plain, .small))
                        .fixedSize()
                }
            }
            Text(verbatim: text).foregroundStyle(Theme.ui.text2)
                .font(Theme.Typography.secondary.font())
                .lineLimit(Theme.EditorSettings.hintLines, reservesSpace: true)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, Theme.cardRowPaddingV)
        .padding(.horizontal, Theme.cardRowPaddingH)
        .sheetCard()
    }

    // MARK: Colors

    /// The preview stays in view while the list scrolls: a pinned header above the list, or — in a wide window — a
    /// pinned header of no height whose preview hangs beside the list (the list leaves it the room on the right).
    private func editorColors(_ ed: EditorSettingsModel) -> some View {
        let beside = ed.previewBeside
        typealias S = Theme.EditorSettings
        return CardSection(title: L10n.s(.edColors), card: false) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    EditorColorList(model: ed)
                        .padding(.trailing, beside ? S.besidePreviewWidth + S.besideGap : 0)
                        // The hanging preview never runs past the list into the next section.
                        .frame(minHeight: beside ? S.headerHeight + 1 + CGFloat(EditorPreview.visibleLines(ed.pageHeight)) * S.previewLineHeight
                               + 2 * S.previewPaddingV : 0, alignment: .top)
                } header: {
                    if beside {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            previewCard(ed).frame(width: S.besidePreviewWidth)
                        }
                        .frame(height: 0, alignment: .top)
                    } else {
                        previewCard(ed)
                            .padding(.bottom, Theme.settingsHeaderGap)
                            .background(Theme.ui.bg0)  // the page's background, under the pinned preview
                    }
                }
            }
        }
    }

    private func previewCard(_ ed: EditorSettingsModel) -> some View {
        VStack(spacing: 0) {
            HStack {
                Segmented(selection: ed.sample, options: EditorPreviewSample.allCases.map { ($0, $0.title) }) { ed.sample = $0 }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.cardRowPaddingH)
            .frame(height: Theme.EditorSettings.headerHeight)
            Rectangle().fill(Theme.ui.line2).frame(height: 1)
            EditorPreview(model: ed, options: options)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius))
        .sheetCard()
    }

    // MARK: Options

    private var editorFont: some View {
        CardSection(title: L10n.s(.edFontSection)) {
            row(L10n.s(.edFont), first: true) { FontPicker(family: options.fontFamily) { family in
                if let family { setOption("editor_font_family", family) { $0.fontFamily = family } }
                else { resetOption("editor_font_family") { $0.fontFamily = nil } }
            } }
            row(L10n.s(.edSize)) {
                SettingsStepper(value: L10n.f(.edPt, options.fontSize),
                                canDown: options.fontSize > EditorOptions.fontSizes.lowerBound,
                                canUp: options.fontSize < EditorOptions.fontSizes.upperBound) { step in
                    let size = options.fontSize + step
                    setOption("editor_font_size", String(size)) { $0.fontSize = size }
                }
            }
            row(L10n.s(.edLineHeight), hint: L10n.s(.edLineHeightTip)) {
                let auto = options.lineHeight == 0
                // «Авто» left of the stepper: the stepper keeps its place at the right edge.
                if !auto {
                    Button(L10n.s(.edAuto)) { resetOption("editor_line_height") { $0.lineHeight = 0 } }
                        .buttonStyle(.hangar(.plain, .small))
                        .fixedSize()
                }
                SettingsStepper(value: auto ? L10n.f(.edLineAuto, options.resolvedLineHeight) : L10n.f(.edPt, options.lineHeight),
                                canDown: options.resolvedLineHeight > EditorOptions.lineHeights.lowerBound,
                                canUp: options.resolvedLineHeight < EditorOptions.lineHeights.upperBound) { step in
                    let height = options.resolvedLineHeight + step
                    setOption("editor_line_height", String(height)) { $0.lineHeight = height }
                }
            }
            row(L10n.s(.edLigatures), hint: L10n.s(.edLigaturesTip)) {
                CardSwitch(on: options.ligatures) { on in setOption("editor_ligatures", flag: on) { $0.ligatures = on } }
            }
        }
    }

    /// Under the editor's font, which looks like the terminal's too (HD-195): that one is Ghostty's, only its file is opened.
    private var terminalFont: some View {
        let file = GhosttyApp.userConfigFile()
        let path = tildePath(file.url.path)
        return CardSection {
            row(L10n.s(.terminalFont), hint: L10n.f(file.exists ? .terminalFontHint : .terminalFontNoFile, path), first: true) {
                if file.exists {
                    Button(L10n.s(.openFile)) { openText(file.url) }
                        .buttonStyle(.hangar(.secondary))
                        .fixedSize()
                }
            }
        }
    }

    /// A file named `config` has no app of its own: the default text editor, as Ghostty opens it.
    private func openText(_ url: URL) {
        guard let editor = NSWorkspace.shared.urlForApplication(toOpen: .plainText) else {
            return NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }

    private var editorIndent: some View {
        CardSection(title: L10n.s(.edIndentSection)) {
            row(L10n.s(.edTabSize), first: true) {
                Segmented(selection: options.tabSize, options: [(2, "2"), (4, "4"), (8, "8")]) { n in
                    setOption("editor_tab_size", String(n)) { $0.tabSize = n }
                }
            }
            row(L10n.s(.edDetect), hint: L10n.s(.edDetectTip)) {
                CardSwitch(on: options.detectIndentation) { on in setOption("editor_detect_indentation", flag: on) { $0.detectIndentation = on } }
            }
            row(L10n.s(.edWrap)) {
                Segmented(selection: options.wordWrap, options: [(false, L10n.s(.edWrapOff)), (true, L10n.s(.edWrapOn))]) { on in
                    setOption("editor_word_wrap", on ? "on" : "off") { $0.wordWrap = on }
                }
            }
        }
    }

    private var editorView: some View {
        CardSection(title: L10n.s(.edViewSection)) {
            row(L10n.s(.edLineHighlight), first: true) {
                PickMenu(selection: options.lineHighlight, options: [(.none, L10n.s(.edLhNone)), (.gutter, L10n.s(.edLhGutter)),
                                                                     (.line, L10n.s(.edLhLine)), (.all, L10n.s(.edLhAll))]) { v in
                    setOption("editor_line_highlight", v.rawValue) { $0.lineHighlight = v }
                }
            }
            row(L10n.s(.edCursor)) {
                PickMenu(selection: options.cursorStyle, options: [(.line, L10n.s(.edCursorLine)), (.block, L10n.s(.edCursorBlock)),
                                                                   (.underline, L10n.s(.edCursorUnderline))]) { v in
                    setOption("editor_cursor_style", v.rawValue) { $0.cursorStyle = v }
                }
            }
            row(L10n.s(.edBlink)) {
                PickMenu(selection: options.cursorBlinking, options: [(.blink, L10n.s(.edBlinkBlink)), (.smooth, L10n.s(.edBlinkSmooth)),
                                                                      (.solid, L10n.s(.edBlinkSolid))]) { v in
                    setOption("editor_cursor_blinking", v.rawValue) { $0.cursorBlinking = v }
                }
            }
            row(L10n.s(.edWhitespace)) {
                PickMenu(selection: options.whitespace, options: [(.none, L10n.s(.edWsNone)), (.selection, L10n.s(.edWsSelection)),
                                                                  (.all, L10n.s(.edWsAll))]) { v in
                    setOption("editor_whitespace", v.rawValue) { $0.whitespace = v }
                }
            }
            row(L10n.s(.edBracketColors)) {
                CardSwitch(on: options.bracketColors) { on in setOption("editor_bracket_colors", flag: on) { $0.bracketColors = on } }
            }
            row(L10n.s(.edBracketGuides)) {
                PickMenu(selection: options.bracketGuides, options: [(.none, L10n.s(.edGuidesNone)), (.active, L10n.s(.edGuidesActive)),
                                                                     (.all, L10n.s(.edGuidesAll))]) { v in
                    setOption("editor_bracket_guides", v.rawValue) { $0.bracketGuides = v }
                }
            }
            row(L10n.s(.edIndentGuides)) {
                CardSwitch(on: options.indentGuides) { on in setOption("editor_indent_guides", flag: on) { $0.indentGuides = on } }
            }
            row(L10n.editorRainbowTitle) {
                CardSwitch(on: app.config.editorRainbowIndent) { on in
                    save { try app.setEditorAppearance("editor_rainbow_indent", flag: on) { $0.editorRainbowIndent = on } }
                }
            }
            row(L10n.editorTodoTitle) {
                CardSwitch(on: app.config.editorTodoHighlight) { on in
                    save { try app.setEditorAppearance("editor_todo_highlight", flag: on) { $0.editorTodoHighlight = on } }
                }
            }
        }
    }

    private func setOption(_ key: String, _ value: String, apply: @escaping (inout EditorOptions) -> Void) {
        save { try app.setEditorAppearance(key, value) { apply(&$0.editorOptions) } }
    }

    private func setOption(_ key: String, flag: Bool, apply: @escaping (inout EditorOptions) -> Void) {
        save { try app.setEditorAppearance(key, flag: flag) { apply(&$0.editorOptions) } }
    }

    private func resetOption(_ key: String, apply: @escaping (inout EditorOptions) -> Void) {
        save { try app.resetEditorOption(key) { apply(&$0.editorOptions) } }
    }
}

// MARK: - Parts

/// An app theme as a tile (themes-v1.html `.tcard`): a mini window in its own colours — title bar, sidebar and a few
/// lines of code in the editor theme it carries (HD-109) — over its name; the chosen one is outlined in the current `accent`.
private struct AppThemeTile: View {
    let theme: AppTheme
    let selected: Bool
    let choose: () -> Void
    @State private var hover = false

    private typealias S = Theme.EditorSettings
    private static let code: [[(String, EditorColor)]] = [
        [("// app.ts", .comment)],
        [("const", .keyword), (" ", .text), ("MAX", .constant), (" ", .text), ("=", .operator), (" ", .text), ("12", .number),
         (";", .punctuation)],
        [("function", .keyword), (" ", .text), ("load", .function), ("()", .bracket1), (" ", .text), ("{", .bracket1)],
        [("  ", .text), ("return", .control), (" ", .text), ("\"utf8\"", .string), (";", .punctuation)],
        [("}", .bracket1)],
    ]

    @MainActor static func name(_ theme: AppTheme) -> String {
        switch theme {
        case .darkPlus: "VS Code Dark+"
        case .graphite: L10n.themeGraphite
        case .navy: "Hangar Navy"
        }
    }

    var body: some View {
        let p = ThemePalette.of(theme)
        let code = EditorTheme(palette: .theme, customBase: .darkModern, custom: [:], app: theme)
        let shape = RoundedRectangle(cornerRadius: Theme.themeTileRadius)
        Button { if !selected { choose() } } label: {
            VStack(spacing: Theme.settingsHeaderGap) {
                VStack(spacing: 0) {
                    Theme.ui.of(p.bg1).frame(height: S.tileTitlebar)
                    HStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: S.tileSidebarGap) {
                            Capsule().fill(Theme.ui.of(p.accent)).frame(height: S.tileSidebarBar)
                            Capsule().fill(Theme.ui.of(p.text3)).frame(width: S.tileSidebarShort, height: S.tileSidebarBar)
                            Capsule().fill(Theme.ui.of(p.text3)).frame(height: S.tileSidebarBar)
                        }
                        .padding(S.tileSidebarPadding)
                        .frame(width: Theme.themeTileStrip, alignment: .topLeading)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .background(Theme.ui.of(p.bg1))
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Self.code.indices, id: \.self) { i in
                                Self.code[i].reduce(Text(verbatim: "")) { text, part in
                                    text + Text(verbatim: part.0).foregroundStyle(Theme.ui.editor(code.hex(part.1)))
                                        .italic(part.1 == .comment && code.italicComments)
                                }
                                .frame(height: S.tileLineHeight)
                            }
                        }
                        .font(.system(size: S.tileFont, design: .monospaced))
                        .lineLimit(1)
                        .padding(.horizontal, S.tileCodePadding)
                        .padding(.vertical, S.tileCodePaddingV)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(Theme.ui.editor(code.hex(.background)))
                        .clipped()
                    }
                }
                .frame(height: S.tileHeight)
                .clipShape(shape)
                .overlay(shape.strokeBorder(selected ? Theme.ui.accent : hover ? Theme.ui.text3 : Theme.ui.line2,
                                            lineWidth: selected ? Theme.themeTileBorder : 1))
                Text(verbatim: Self.name(theme)).lineLimit(1)
                    .foregroundStyle(selected ? Theme.ui.text0 : Theme.ui.text2)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHand(!selected)
        .onHover { h in hover = h }
        .accessibilityLabel(Self.name(theme))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// The color list: «Синтаксис», «Редактор», «Diff», each folding; a row is a swatch, its name and the hex (a changed
/// one has a dot, and «Сбросить» under the pointer). Hover lights its tokens in the preview, a click opens the popover.
private struct EditorColorList: View {
    @Bindable var model: EditorSettingsModel
    private typealias S = Theme.EditorSettings

    private static let editorRows: [EditorColor] = [.background, .line, .selection, .find, .gutter, .gutterActive, .cursor, .indent,
                                                   .indentActive, .whitespace, .bracket1]

    var body: some View {
        let theme = model.theme
        VStack(spacing: 0) {
            ForEach(EditorColorSection.allCases, id: \.self) { section in
                header(section, first: section == .syntax)
                if model.expanded.contains(section) {
                    ForEach(rows(section), id: \.self) { color in row(color, theme: theme) }
                }
            }
        }
        .padding(.bottom, Theme.pickPaddingV)
        .sheetCard()
    }

    private func rows(_ section: EditorColorSection) -> [EditorColor] {
        section == .editor ? Self.editorRows : EditorColor.allCases.filter { $0.section == section }
    }

    private func title(_ section: EditorColorSection) -> String {
        switch section {
        case .syntax: L10n.s(.edSyntax)
        case .editor: L10n.s(.editor)
        case .diff: "Diff"
        }
    }

    private func header(_ section: EditorColorSection, first: Bool) -> some View {
        let open = model.expanded.contains(section)
        return Button {
            if open { model.expanded.remove(section) } else { model.expanded.insert(section) }
        } label: {
            HStack(spacing: Theme.pickGap) {
                IconView(icon: open ? .chevronDown : .chevronRight, size: Theme.pickChevronSize, tint: Theme.ui.text3)
                Text(verbatim: title(section)).font(Theme.Typography.caption.font(.semibold)).foregroundStyle(Theme.ui.text3)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.cardRowPaddingH)
            .frame(height: S.groupHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHand()
        .overlay(alignment: .top) { Rectangle().fill(Theme.ui.line).frame(height: 1).opacity(first ? 0 : 1) }
        .accessibilityAddTraits(open ? .isSelected : [])
    }

    private func row(_ color: EditorColor, theme: EditorTheme) -> some View {
        let brackets = color == .bracket1
        let group: [EditorColor] = brackets ? [.bracket1, .bracket2, .bracket3] : [color]
        let changed = group.filter { theme.changed.contains($0) }
        let hovered = model.hovered == color
        return HStack(spacing: Theme.pickGap) {
            Circle().fill(Theme.ui.accentText).frame(width: S.modifiedDot, height: S.modifiedDot)
                .opacity(changed.isEmpty ? 0 : 1)
                .frame(width: S.dotSlot)
            HStack(spacing: S.swatchGap) {
                ForEach(group, id: \.self) { c in
                    EditorSwatch(hex: theme.hex(c))
                        .contentShape(Rectangle())
                        .onTapGesture { model.open(c, anchor: "row-\(c.rawValue)") }
                        .popover(isPresented: presented("row-\(c.rawValue)"), arrowEdge: .leading) { EditorColorPopover(model: model) }
                        .help(brackets ? c.title : "")
                }
            }
            Text(verbatim: brackets ? L10n.s(.edcBrackets) : color.title).foregroundStyle(Theme.ui.text1).lineLimit(1)
            Spacer(minLength: Theme.cardRowGap)
            if hovered, !changed.isEmpty {
                IconButton(icon: .restore, help: L10n.f(.edResetTo, EditorSettingsModel.name(theme.base))) {
                    for c in changed { model.reset(c) }
                }
            } else if !brackets {
                Text(verbatim: theme.hex(color)).font(Theme.Typography.monoSmall.font()).foregroundStyle(Theme.ui.text3)
                    .fixedSize()
            }
        }
        .padding(.trailing, Theme.cardRowPaddingH)
        .frame(height: S.rowHeight)
        .background(hovered ? Theme.ui.hover : .clear)
        .contentShape(Rectangle())
        .onHover { h in
            if h { model.hover(color) } else if model.hovered == color { model.hover(nil) }
        }
        .onTapGesture { model.open(color, anchor: "row-\(color.rawValue)") }
        .pointingHand()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func presented(_ anchor: String) -> Binding<Bool> {
        Binding(get: { model.editing != nil && model.anchor == anchor }, set: { if !$0, model.anchor == anchor { model.close() } })
    }
}

/// `− value +` for the font size and line height.
private struct SettingsStepper: View {
    let value: String
    let canDown: Bool
    let canUp: Bool
    let step: (Int) -> Void

    var body: some View {
        // The segment's track, with small icon-sized buttons.
        let shape = RoundedRectangle(cornerRadius: Theme.Control.segmentTrackRadius)
        HStack(spacing: 0) {
            Button("−") { step(-1) }.buttonStyle(IconButtonStyle()).disabled(!canDown).help(L10n.s(.edSmaller))
            Text(verbatim: value).font(Theme.Typography.mono.font()).foregroundStyle(Theme.ui.text1)
                .frame(minWidth: Theme.EditorSettings.stepperValueWidth)
            Button("+") { step(1) }.buttonStyle(IconButtonStyle()).disabled(!canUp).help(L10n.s(.edLarger))
        }
        .font(Theme.Typography.body.font())
        .padding(Theme.Control.segmentPadding)
        .fixedSize()
        .background(shape.fill(Theme.ui.field))
        .overlay(shape.strokeBorder(Theme.ui.line2))
    }
}

/// A drop-down for choices too wide for a segment at the window's minimum width: a `.regular` popup button, the
/// options in the one menu, the current one checked.
struct PickMenu<Value: Equatable>: View {
    let selection: Value
    let options: [(Value, String)]
    let choose: (Value) -> Void

    var body: some View {
        PopupButton(title: options.first { $0.0 == selection }?.1 ?? "", size: .regular) {
            PopoverMenuContent(options.map { value, title in
                .item(PopoverMenuItem(title: title, checked: value == selection) { if value != selection { choose(value) } })
            })
        }
        .fixedSize()
    }
}

/// The font: SF Mono (system) and the installed monospaced families; the menu scrolls and finds by name.
private struct FontPicker: View {
    let family: String?
    let choose: (String?) -> Void

    var body: some View {
        PopupButton(title: family ?? L10n.s(.edSystemFont), size: .regular) {
            let all = [(L10n.s(.edSystemFont), nil as String?)] + Self.families().map { ($0, $0 as String?) }
            return PopoverMenuContent(search: .init(placeholder: L10n.s(.edFont), highlightFirst: true)) { query in
                let q = query.trimmingCharacters(in: .whitespaces)
                return all.filter { q.isEmpty || $0.0.localizedCaseInsensitiveContains(q) }.map { title, value in
                    .item(PopoverMenuItem(title: title, checked: value == family) { choose(value) })
                }
            }
        }
        .fixedSize()
    }

    /// Fixed-pitch families a CSS font list can name as is (hidden `.`-families left out).
    static func families() -> [String] {
        let names = NSFontManager.shared.availableFontNames(with: .fixedPitchFontMask) ?? []
        let families = Set(names.compactMap { NSFont(name: $0, size: 12)?.familyName })
        return families.filter { !$0.hasPrefix(".") && HangarConfig.isValidFontFamily($0) }.sorted()
    }
}

/// The groups of «Оформление», in page order (HD-165).
enum AppearanceAnchor: CaseIterable {
    case theme, editor, colors, font, indent, view

    @MainActor var title: String {
        switch self {
        case .theme: L10n.themeTitle
        case .editor: L10n.editor
        case .colors: L10n.s(.edColors)
        case .font: L10n.s(.edFont)
        case .indent: L10n.s(.edIndentSection)
        case .view: L10n.s(.edViewSection)
        }
    }
}

#if DEBUG
/// Debug channel `settingsJump <anchor index>`: as a click on that link (an inactive window drops synthetic clicks).
@MainActor var debugAppearanceJump: ((AppearanceAnchor) -> Void)?
#endif
