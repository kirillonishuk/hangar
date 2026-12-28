import SwiftUI
import Workspace

/// Settings → «Основные»: the period, and under it — only while it is on — whether conversations go too.
struct CleanupSettingsCard: View {
    let cleaner: ChatCleaner
    /// The sheet that asks before anything new is agreed to.
    let ask: (CleanupTerms) -> Void
    let failed: (Error) -> Void

    var body: some View {
        CardSection {
            SettingsRow(label: L10n.cleanupTitle, first: true) { Text(verbatim: hint) } value: {
                if cleaner.needsConsent, let period = cleaner.period {
                    Button(L10n.cleanupTurnOnAsk) { ask(CleanupTerms(period: period, withConversations: false)) }
                        .buttonStyle(.hangar(.secondary))
                        .fixedSize()
                }
                PopupButton(title: L10n.cleanupPeriod(cleaner.period), size: .regular) {
                    PopoverMenuContent(([nil] + CleanupPeriod.allCases).map { (period: CleanupPeriod?) in
                        PopoverMenuEntry.item(PopoverMenuItem(title: L10n.cleanupPeriod(period), checked: cleaner.period == period) { choose(period) })
                    })
                }
                .fixedSize()
            }
            if let terms = cleaner.terms {
                SettingsRow(label: L10n.cleanupConversations) { Text(verbatim: L10n.cleanupConversationsHint) } value: {
                    CardSwitch(on: terms.withConversations) { on in
                        if let new = cleaner.chooseConversations(on) { ask(new) }
                    }
                }
            }
        }
    }

    private var hint: String {
        cleaner.needsConsent ? L10n.cleanupNotOn : cleaner.period == nil ? L10n.cleanupOffHint : L10n.cleanupOnHint
    }

    private func choose(_ period: CleanupPeriod?) {
        do { if let new = try cleaner.choose(period) { ask(new) } } catch { failed(error) }
    }
}

/// Before turning on: how many go, and what does not. Nothing is agreed to until «Включить».
struct CleanupOfferSheet: View {
    let cleaner: ChatCleaner
    /// The checkbox stands ticked only when the sheet was opened by the switch about conversations.
    @State var terms: CleanupTerms
    let failed: (Error) -> Void
    let end: () -> Void
    @State private var offer: CleanupOffer?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L10n.cleanupAsk(terms.period))
            VStack(alignment: .leading, spacing: Theme.sheetFieldGap) {
                VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
                    Text(verbatim: offer.map { L10n.cleanupNow($0.names.count) } ?? L10n.cleanupCounting).foregroundStyle(Theme.ui.text1)
                    if let offer, !offer.names.isEmpty { NameRows(rows: offer.names.enumerated().map { .init(id: "\($0)", title: $1, reason: "", detail: "") }) }
                }
                VStack(alignment: .leading, spacing: Theme.Space.s2) {
                    Checkbox(L10n.cleanupMove(offer.flatMap { $0.bytes > 0 ? L10n.fileSize($0.bytes) : nil }), isOn: $terms.withConversations)
                    SheetLine(terms.withConversations ? L10n.deleteFreesSpace : L10n.deleteConversationsStay)
                }
                VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
                    if let offer, offer.old > 0 { SheetLine(L10n.cleanupOld(offer.old)) }
                    SheetLine(L10n.cleanupNever)
                    SheetLine(L10n.cleanupWarnsFirst)
                }
            }
            .padding(.top, Theme.sheetFieldsTop)
            SheetFooter {
                Button(L10n.cancel, action: end).buttonStyle(.hangar(.secondary)).keyboardShortcut(.cancelAction)
                Button(L10n.cleanupTurnOn) {
                    do { try cleaner.agree(terms) } catch { failed(error) }
                    end()
                }
                .buttonStyle(.hangar(.primary))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(offer == nil)  // not before it is known how many
            }
        }
        .sheetFrame()
        .task { offer = await cleaner.offer(terms) }
    }
}

/// «До 8 чатов удалится после 30 дек., 18:40 · Показать · Оставить · ×». On the screen of the active window it begins the day's wait.
struct CleanupAnnouncementRow: View {
    let cleaner: ChatCleaner
    let count: Int
    let show: () -> Void
    @Environment(\.controlActiveState) private var active

    var body: some View {
        CleanupRow(text: cleaner.isLastCall ? L10n.cleanupInAMinute(count) : L10n.cleanupAfter(count, cleaner.deadline), show: show, closeHelp: L10n.cleanupHide, close: cleaner.closeAnnouncement) {
            Button(L10n.cleanupKeep, action: cleaner.keepAnnounced).buttonStyle(.hangar(.primary, .small))
        }
        .onChange(of: active == .key, initial: true) { _, key in cleaner.announcementShown(active: key) }
        .onChange(of: cleaner.isLastCall) { cleaner.announcementShown(active: active == .key) }
    }
}

struct CleanupReportRow: View {
    let cleaner: ChatCleaner
    let report: CleanupReport
    let show: () -> Void

    var body: some View {
        CleanupRow(text: L10n.cleanupDone(report), show: show, close: cleaner.closeReport) { EmptyView() }
    }
}

private struct CleanupRow<More: View>: View {
    let text: String
    let show: () -> Void
    var closeHelp = L10n.close
    let close: () -> Void
    @ViewBuilder var more: More

    // shortcut: the toast's frame as in UndoToast.swift, whose helper is private there; one helper when that file is free.
    var body: some View {
        HStack(spacing: Theme.Space.s2) {
            Text(verbatim: text).foregroundStyle(Theme.ui.text1)
            Button(L10n.cleanupShow, action: show).buttonStyle(.hangar(.secondary, .small))
            more
            IconButton(icon: .close, size: .small, help: closeHelp, action: close)
        }
        .font(Theme.Typography.body.font())
        .lineLimit(1)
        .padding(.leading, Theme.Space.s3)
        .padding(.trailing, (Theme.Height.rowLarge - Theme.Height.controlSmall) / 2)
        .frame(height: Theme.Height.rowLarge)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.popover).fill(Theme.ui.bg2)
            .shadow(color: .black.opacity(Theme.toastShadow.opacity), radius: Theme.toastShadow.radius, y: Theme.toastShadow.y))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.popover).stroke(Theme.ui.line2, lineWidth: 1))
        .fixedSize()
    }
}

/// «Показать» of the announcement.
struct CleanupAnnouncementSheet: View {
    let cleaner: ChatCleaner
    let announcement: CleanupAnnouncement
    let end: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: cleaner.isLastCall ? L10n.cleanupInAMinute(announcement.chats.count) : L10n.cleanupAfter(announcement.chats.count, cleaner.deadline))
            VStack(alignment: .leading, spacing: Theme.sheetFieldGap) {
                NameRows(rows: cleaner.names(announcement.chats).enumerated().map { .init(id: "\($0)", title: $1, reason: "", detail: "") })
                VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
                    SheetLine(announcement.terms.withConversations ? L10n.cleanupMovesNote : L10n.deleteConversationsStay)
                    SheetLine(L10n.cleanupKeepNote)
                }
            }
            .padding(.top, Theme.sheetFieldsTop)
            SheetFooter {
                Button(L10n.cleanupKeep) { cleaner.keepAnnounced(); end() }.buttonStyle(.hangar(.secondary))
                Button(L10n.ok, action: end).buttonStyle(.hangar(.primary)).keyboardShortcut(.defaultAction)
                    .background { Button("", action: end).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
            }
        }
        .sheetFrame()
        .onAppear { cleaner.listShown(true) }
        .onDisappear { cleaner.listShown(false) }
    }
}

/// «Показать» of the report: what went and what of it is still there, what stayed and why.
struct CleanupReportSheet: View {
    let report: CleanupReport
    let end: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: L10n.cleanupDone(report))
            VStack(alignment: .leading, spacing: Theme.sheetFieldGap) {
                if !report.gone.isEmpty {
                    NameRows(rows: report.gone.enumerated().map { .init(id: "\($0)", title: $1.name, reason: L10n.cleanupLeft($1), detail: L10n.cleanupLeft($1)) })
                }
                if !report.stayed.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.sheetLineGap) {
                        if !report.gone.isEmpty { SheetLine(L10n.cleanupStayed, Theme.ui.text1) }
                        NameRows(rows: report.stayed.enumerated().map {
                            .init(id: "\($0)", title: $1.name, reason: L10n.cleanupStay($1.why), detail: $1.folder.map(tildePath) ?? L10n.cleanupStay($1.why))
                        })
                    }
                }
            }
            .padding(.top, Theme.sheetFieldsTop)
            SheetFooter {
                Button(L10n.ok, action: end).buttonStyle(.hangar(.primary)).keyboardShortcut(.defaultAction)
                    .background { Button("", action: end).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
            }
        }
        .sheetFrame()
    }
}

/// `FoldingRows` that keeps for itself whether it is unfolded.
private struct NameRows: View {
    let rows: [FoldingRows.Row]
    @State private var unfolded = false

    var body: some View { FoldingRows(rows: rows, unfolded: $unfolded) }
}

#if DEBUG
extension MainWindowController {
    /// This run's own memory of it, lost with the process; the clock goes `cleanup ahead <hours>`.
    private static var debugCleaner: ChatCleaner?
    private static var debugPeriod: CleanupPeriod?
    private static var debugAhead: TimeInterval = 0

    /// `cleanup period <days|none>`, `offer [conversations]`, `on [conversations]`, `ahead <hours>`, `wake`, `card`, `row`, `list`, `close`:
    /// over this run's own folders; `claude` is never asked (nothing is open in it).
    func debugCleanup(_ arg: String) {
        let words = arg.split(separator: " ").map(String.init)
        app.askClaudeAgents = { [] }
        app.clock = { Date().addingTimeInterval(Self.debugAhead) }
        let cleaner = Self.debugCleaner ?? ChatCleaner(app: app, stored: CleanupState(), period: { Self.debugPeriod }, setPeriod: { Self.debugPeriod = $0 }, save: { _ in })
        Self.debugCleaner = cleaner
        let terms = CleanupTerms(period: Self.debugPeriod ?? .week, withConversations: words.contains("conversations"))
        func sheet(_ view: some View) { window?.beginHangarSheet { _ in view } }
        func end() { window?.attachedSheet.map { window?.endSheet($0) } }
        switch words.first {
        case "period": Self.debugPeriod = words.last.flatMap(Int.init).flatMap(CleanupPeriod.init)
        case "offer": sheet(CleanupOfferSheet(cleaner: cleaner, terms: terms, failed: { _ in }, end: end))
        case "on": try? cleaner.agree(terms)
        case "ahead": Self.debugAhead = (words.last.flatMap(Double.init) ?? 0) * 3600
        case "wake": cleaner.wake()
        case "seen": cleaner.announcementShown(active: true)
        case "card": sheet(CleanupSettingsCard(cleaner: cleaner, ask: { _ in }, failed: { _ in }).padding(Theme.settingsPagePaddingH).sheetFrame(width: Theme.settingsSize.width - Theme.settingsSidebarWidth))
        case "row":
            sheet(VStack {
                if let a = cleaner.announcement { CleanupAnnouncementRow(cleaner: cleaner, count: a.chats.count, show: {}) }
                if let r = cleaner.stored.report { CleanupReportRow(cleaner: cleaner, report: r, show: {}) }
            }.padding(Theme.settingsPagePaddingH).background(Theme.ui.bg0))
        case "list":
            if let a = cleaner.announcement { sheet(CleanupAnnouncementSheet(cleaner: cleaner, announcement: a, end: end)) }
            else if let r = cleaner.stored.report { sheet(CleanupReportSheet(report: r, end: end)) }
        default: end()
        }
    }
}
#endif
