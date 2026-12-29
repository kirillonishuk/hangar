import SwiftUI
import Workspace

/// Settings → «Основные», rows of the first card: the period, and under it — only while it is on — whether conversations go too.
struct CleanupSettingsRows: View {
    let cleaner: ChatCleaner
    /// false in a second Hangar: the state it would be written to is the other's.
    let allowed: Bool
    /// The sheet that asks before anything new is agreed to.
    let ask: (CleanupTerms) -> Void
    let save: (() throws -> Void) -> Void

    var body: some View {
        Group {
            SettingsRow(L10n.cleanupTitle, hint: hint) {
                if cleaner.needsConsent, let period = cleaner.period {
                    Button(L10n.cleanupTurnOnAsk) { ask(CleanupTerms(period: period, withConversations: false)) }
                        .buttonStyle(.hangar(.secondary))
                        .fixedSize()
                }
                PopupButton(title: L10n.cleanupPeriod(cleaner.period), size: .regular) {
                    PopoverMenuContent(([nil] + CleanupPeriod.allCases).map { (period: CleanupPeriod?) in
                        PopoverMenuEntry.item(PopoverMenuItem(title: L10n.cleanupPeriod(period), checked: cleaner.period == period) {
                            save { if let new = try cleaner.choose(period) { ask(new) } }
                        })
                    })
                }
                .fixedSize()
            }
            if let terms = cleaner.terms {
                SettingsRow(L10n.cleanupConversations, hint: L10n.cleanupConversationsHint) {
                    CardSwitch(on: terms.withConversations) { on in
                        if let new = cleaner.chooseConversations(on) { ask(new) }
                    }
                }
            }
        }
        .disabled(!allowed)
    }

    private var hint: String {
        cleaner.needsConsent ? L10n.cleanupNotOn : cleaner.period == nil ? L10n.cleanupOffHint : L10n.cleanupOnHint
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
    let announcement: CleanupAnnouncement
    let show: () -> Void

    var body: some View {
        let n = announcement.chats.count, last = cleaner.isLastCall
        CleanupRow(text: last ? L10n.cleanupInAMinute(n) : L10n.cleanupAfter(n, cleaner.deadline),
                   short: L10n.cleanupShort(n, last ? nil : cleaner.deadline), show: show, closeHelp: L10n.cleanupHide, close: cleaner.closeAnnouncement) {
            Button(L10n.cleanupKeep, action: cleaner.keepAnnounced).buttonStyle(.hangar(.primary, .small)).fixedSize()
        }
        .onAppear { cleaner.rowAppeared(announcement.made) }
        .onDisappear { cleaner.rowDisappeared(announcement.made) }
        .onChange(of: last) { cleaner.rowMayBeSeen() }
    }
}

struct CleanupReportRow: View {
    let cleaner: ChatCleaner
    let report: CleanupReport
    let show: () -> Void

    var body: some View {
        CleanupRow(text: L10n.cleanupDone(report), short: L10n.cleanupDone(report), show: show, close: cleaner.closeReport) { EmptyView() }
    }
}

private struct CleanupRow<More: View>: View {
    let text: String
    /// For a narrow window.
    let short: String
    let show: () -> Void
    var closeHelp = L10n.close
    let close: () -> Void
    @ViewBuilder var more: More

    var body: some View {
        HStack(spacing: Theme.Space.s2) {
            ViewThatFits(in: .horizontal) {
                Text(verbatim: text)
                Text(verbatim: short).truncationMode(.middle)
            }
            .foregroundStyle(Theme.ui.text1)
            .help(text)
            Button(L10n.cleanupShow, action: show).buttonStyle(.hangar(.secondary, .small)).fixedSize()
            more
            IconButton(icon: .close, size: .small, help: closeHelp, action: close)
        }
        .toastChrome()
    }
}

extension MainWindowController {
    /// The announcement's names while there is one, else the report.
    func showCleanupList() {
        guard let window, window.attachedSheet == nil else { return }
        let cleaner = app.chatCleaner
        if let a = cleaner.announcement {
            // `done`: however it went, even without the view hearing of it, `wake()` must not stay silent.
            window.beginHangarSheet({ end in CleanupAnnouncementSheet(cleaner: cleaner, announcement: a) { end(.OK) } },
                                    done: { _ in cleaner.listShown(false) })
        } else if let report = cleaner.report {
            window.beginHangarSheet { end in CleanupReportSheet(report: report) { end(.OK) } }
        }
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
    /// `cleanup offer [conversations]`, `on [conversations]`, `ahead <hours>` (the clock), `slowTrash <s>`, `wake`, `seen`, `list`, `keep`,
    /// `hide`, `close`: over this run's own folders; `claude` is never asked (nothing is open in it).
    func debugCleanup(_ arg: String) {
        let words = arg.split(separator: " ").map(String.init), number = words.last.flatMap(Double.init) ?? 0
        app.askClaudeAgents = { [] }
        let cleaner = app.chatCleaner
        let terms = CleanupTerms(period: cleaner.period ?? .week, withConversations: words.contains("conversations"))
        switch words.first {
        case "offer": settings.model.askCleanup(terms)
        case "on": try? cleaner.agree(terms)
        case "ahead": app.clock = { Date().addingTimeInterval(number * 3600) }
        case "slowTrash":
            let trash = app.chatTrash
            app.chatTrash = { Thread.sleep(forTimeInterval: number); try trash($0) }
        case "wake": cleaner.wake()
        case "seen": cleaner.announcementShown(active: true)
        case "list": showCleanupList()
        case "keep": cleaner.keepAnnounced()
        case "hide": cleaner.closeAnnouncement()
        default: for w in [window, settings.window] { w?.attachedSheet.map { w?.endSheet($0) } }
        }
    }
}
#endif
