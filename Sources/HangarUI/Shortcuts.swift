import AppKit

public enum Shortcut: Equatable, CaseIterable {
    case newTask, newTaskSheet, newFreeChat, newSubSession, newTab, closeTab, splitRight, splitDown, tab(Int), prevTask, nextTask, toggleInspector, toggleSidebar, addProject, settings
    case rename, archiveTask, toggleDrawer, limits, prevTab, nextTab, focusSplit(SplitDirection)
    case inspectorFiles, inspectorChanges, inspectorGit, revealInFinder, copyPath, quickOpen, commandPalette
    case attentionFilter, sessions, findInFiles, nextAttention
    /// The cheatsheet: every key of this table, grouped as the menus (HD-161).
    case shortcuts
    /// The selected chat's last project action (HD-133).
    case runAction
    /// «Только чат»: sidebar on its rail and inspector hidden together (HD-162).
    case chatOnly
    /// Project tabs (HD-184): 1…8 and the last, «Общее», neighbours, the list of all.
    case projectTab(Int), commonTab, prevProject, nextProject, allProjects
    /// Palette only, no key (design system §6: what the status bar's «N работает» did); not in `allCases`, the key table.
    case nextWorking
    /// Palette and «Вид» only, no key (HD-189); not in `allCases` either.
    case keepScreenOn

    public static var allCases: [Shortcut] {
        [.newTask, .newTaskSheet, .newFreeChat, .newSubSession, .newTab, .closeTab, .splitRight, .splitDown] + (1...9).map { .tab($0) }
            + [.prevTask, .nextTask, .toggleInspector, .toggleSidebar, .addProject, .settings, .rename, .archiveTask, .toggleDrawer, .limits]
            + [.prevTab, .nextTab] + [SplitDirection.left, .right, .up, .down].map { .focusSplit($0) }
            + [.inspectorFiles, .inspectorChanges, .inspectorGit, .revealInFinder, .copyPath, .quickOpen, .commandPalette]
            + [.attentionFilter, .sessions, .findInFiles, .nextAttention, .runAction, .shortcuts, .chatOnly]
            + (1...9).map { .projectTab($0) } + [.commonTab, .prevProject, .nextProject, .allProjects]
    }

    /// The physical key (ANSI keyCode, so any layout works), its modifiers and the symbol shown in labels.
    /// One table for matching and labels, so a tooltip can't show a key that does something else.
    var key: (mods: NSEvent.ModifierFlags, code: UInt16, symbol: String) {
        switch self {
        case .newTask: (.command, 45, "N")  // a chat at once (HD-183)
        case .newTaskSheet: ([.command, .shift], 45, "N")  // its sheet: agent, copy, prompt
        case .newFreeChat: ([.command, .option], 45, "N")
        case .newSubSession: ([.command, .option, .shift], 45, "N")  // a sub-chat of the selected chat (HD-128)
        case .addProject: (.command, 31, "O")  // as «Open…»; free in Ghostty and Monaco
        case .newTab: (.command, 17, "T")
        case .closeTab: (.command, 13, "W")
        case .archiveTask: ([.command, .shift], 13, "W")
        case .splitRight: (.command, 2, "D")
        case .splitDown: ([.command, .shift], 2, "D")
        case .tab(let n): (.command, digitKeyCodes.indices.contains(n - 1) ? digitKeyCodes[n - 1] : .max, "\(n)")
        case .prevTask: ([.command, .shift], 33, "[")
        case .nextTask: ([.command, .shift], 30, "]")
        case .toggleInspector: ([.command, .option], 34, "I")
        case .toggleSidebar: (.command, 29, "0")
        case .chatOnly: ([.command, .shift], 29, "0")  // ⌘0 hides the sidebar, ⇧⌘0 both panels; free in Ghostty
        case .settings: (.command, 43, ",")
        case .rename: ([], 120, "F2")
        case .toggleDrawer: (.command, 38, "J")  // as in VS Code
        case .limits: ([.command, .shift], 37, "L")
        case .prevTab: ([.control, .shift], 48, "Tab")
        case .nextTab: (.control, 48, "Tab")
        // ⌘ + arrows alone stay with the terminal.
        case .focusSplit(.left): ([.command, .option], 123, "←")
        case .focusSplit(.right): ([.command, .option], 124, "→")
        case .focusSplit(.up): ([.command, .option], 126, "↑")
        case .focusSplit(.down): ([.command, .option], 125, "↓")
        case .inspectorFiles: ([.command, .option], 18, "1")
        case .inspectorChanges: ([.command, .option], 19, "2")
        case .inspectorGit: ([.command, .option], 20, "3")
        case .revealInFinder: ([.command, .option], 15, "R")
        case .copyPath: ([.command, .option], 8, "C")
        case .quickOpen: (.command, 35, "P")
        case .commandPalette: ([.command, .shift], 35, "P")
        case .attentionFilter: ([.command, .option], 3, "F")
        case .sessions: (.command, 16, "Y")  // as Safari's History; free in Ghostty
        case .findInFiles: ([.command, .shift], 3, "F")  // as in VS Code
        case .nextAttention: ([.command, .option], 0, "A")  // the next leaf in the inbox's order
        case .runAction: (.command, 15, "R")  // as Xcode's Run; free in Ghostty
        case .shortcuts: (.command, 44, "/")  // as in VS Code / Slack; Monaco keeps ⌘/ (toggle comment) while it has the keyboard
        // ⌃⌘ is free in Ghostty and Monaco; the system has only ⌃⌘F, ⌃⌘Q, ⌃⌘Space and ⌃⌘D of it.
        case .projectTab(let n): ([.command, .control], digitKeyCodes.indices.contains(n - 1) ? digitKeyCodes[n - 1] : .max, "\(n)")
        case .commonTab: ([.command, .control], 29, "0")
        case .prevProject: ([.command, .control], 33, "[")
        case .nextProject: ([.command, .control], 30, "]")
        case .allProjects: ([.command, .control], 35, "P")
        case .nextWorking, .keepScreenOn: ([], .max, "")
        }
    }

    /// A held key acts once: its repeats must not open, close or split dozens of tabs.
    var firesOnce: Bool {
        let once: [Shortcut] = [.newTask, .newTaskSheet, .newFreeChat, .addProject, .closeTab, .newTab, .splitRight, .splitDown, .toggleDrawer, .limits, .revealInFinder, .copyPath, .quickOpen, .commandPalette, .nextAttention, .shortcuts, .allProjects]
        return once.contains(self)
    }

    /// «⌥⌘I»: modifiers in the macOS menu order ⌃⌥⇧⌘, then the key.
    var label: String {
        let (mods, _, symbol) = key
        let order: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return order.filter { mods.contains($0.0) }.map(\.1).joined() + symbol
    }
}

/// ⌘⌥ + arrow: focus the split pane on that side.
public enum SplitDirection: Equatable, Sendable {
    case left, right, up, down

    /// ⌘⌥↑/↓ switched tasks before splits had a key (decision HD-039): with no pane on that side they still do.
    var taskFallback: Int? {
        switch self {
        case .up: -1
        case .down: 1
        case .left, .right: nil
        }
    }
}

/// What ⌃Tab steps through: the task's tabs, then its diff tab (if open).
enum TabSlot: Equatable { case tab(UUID), diff }

/// The slot `offset` steps from `current`, wrapping; nil when there is nowhere else to go.
func cycled(_ slots: [TabSlot], from current: TabSlot?, by offset: Int) -> TabSlot? {
    guard let i = current.flatMap(slots.firstIndex(of:)) else { return slots.first }
    guard slots.count > 1 else { return nil }
    return slots[((i + offset) % slots.count + slots.count) % slots.count]
}

/// ANSI keyCodes of the digit row 1…9 (physical keys, so any layout works).
private let digitKeyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]

/// Matches physical keys (keyCode), not characters, so shortcuts work in the Russian layout.
public func shortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Shortcut? {
    let mods = modifiers.intersection([.command, .shift, .option, .control])
    // ⌘B: silent alias of ⌘0, a Pane habit (decision HD-039); labels show ⌘0 only.
    if mods == .command, keyCode == 11 { return .toggleSidebar }
    // ⌃` (physical key left of 1): silent alias of ⌘J, its original key (decision HD-072); labels show ⌘J only.
    if mods == .control, keyCode == 50 { return .toggleDrawer }
    // ⌥⌘4: silent alias of ⇧⌘F, the fourth inspector segment after ⌥⌘1…3 (decision HD-091); labels show ⇧⌘F only.
    if mods == [.command, .option], keyCode == 21 { return .findInFiles }
    return Shortcut.allCases.first { $0.key.mods == mods && $0.key.code == keyCode }
}

/// ⌘Q by keyCode (⌘Й in the ru layout). The key monitor quits on it: with a terminal focused, Ghostty's default
/// `super+q = quit` binding takes the key before the app menu, and Ghostty's app-level quit action does nothing here.
func isQuitKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
    keyCode == 12 && modifiers.intersection([.command, .shift, .option, .control]) == .command
}
