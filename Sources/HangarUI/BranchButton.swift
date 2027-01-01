import AppKit
import Git
import SwiftUI
import Workspace

/// The chat's live HEAD (branch, or short hash when detached), `mono` 12 in a 22 box with a `line2` border, at the
/// right of the chat's tab bar; a crowded bar shows its useful part (`branchShortName`), cut at the end, then only the icon; the whole one is in the tooltip. Opens the branch
/// switcher (spec §3.2) under itself, with the `accent` border and ring while it is open.
struct BranchButton: View {
    let app: AppState
    let task: HangarTask
    let branch: String
    /// The name's width from `TabStrip.bar`; nil: only the icon.
    let name: CGFloat?
    var short = false
    /// «worktree» before the name: the chat works in a copy of its own and there is room to say it.
    var tagged = false
    @State private var hover = false
    @State private var open = false
    @State private var anchor = MenuAnchor()

    nonisolated static func width(name: CGFloat?, tag: CGFloat? = nil) -> CGFloat {
        2 * (Theme.Space.iconGap + Theme.Icon.inline) + Theme.Space.s1 + (name.map { $0 + Theme.Space.s1 } ?? 0) + (tag.map { $0 + Theme.Space.s1 } ?? 0)
    }

    /// The word's width for a chat in its own copy; nil in the project's folder and on `worktree-N`, which says it itself.
    static func tagWidth(of task: HangarTask, branch: String) -> CGFloat? {
        guard case .worktree = task.mode, copyNumber(branch).map(copyName) != branch else { return nil }
        return ceil((L10n.worktreeTag as NSString).size(withAttributes: [.font: Theme.Typography.secondary.nsFont()]).width)
    }

    private var isCopy: Bool { if case .worktree = task.mode { true } else { false } }

    private var help: String {
        guard case .worktree(let path, _, _) = task.mode else { return "\(L10n.gitBranch) \(branch)" }
        return "\(L10n.gitBranch) \(branch)\n" + L10n.chatCopyFolder(abbreviatedHomePath(path))
    }

    /// As wide as the name, up to a cap, so the box hugs a short one.
    static func nameWidth(_ name: String) -> CGFloat {
        min(ceil((name as NSString).size(withAttributes: [.font: Theme.Typography.mono.nsFont()]).width), Theme.branchNameMax)
    }

    private func show() {
        open = true
        showBranchSwitcher(app: app, task: task, below: anchor.view) { open = false }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control)
        Button(action: show) {
            HStack(spacing: Theme.Space.s1) {
                IconView(icon: isCopy ? .worktree : .branch, size: Theme.Icon.inline)
                if tagged, let width = Self.tagWidth(of: task, branch: branch) {
                    Text(verbatim: L10n.worktreeTag)
                        .font(Theme.Typography.secondary.font())
                        .foregroundStyle(Theme.ui.text2)
                        .lineLimit(1)
                        .frame(width: width, alignment: .leading)
                }
                if let name {
                    Text(verbatim: short ? branchShortName(branch) : branch)
                        .font(Theme.Typography.mono.font())
                        .foregroundStyle(Theme.ui.text1)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: name, alignment: .leading)
                }
                IconView(icon: .chevronDown, size: Theme.Icon.inline)
            }
            .padding(.leading, Theme.Space.iconGap)
            .padding(.trailing, Theme.Space.iconGap)
            .frame(height: Theme.Height.controlSmall)
            .background(shape.fill(hover ? Theme.ui.hover : .clear))
            .overlay(shape.strokeBorder(open ? Theme.ui.accent : Theme.ui.line2, lineWidth: 1))
            .background(RoundedRectangle(cornerRadius: Theme.Radius.control + Theme.Control.ringWidth)
                .fill(Theme.ui.accent.opacity(open ? Theme.Opacity.ring : 0))
                .padding(-Theme.Control.ringWidth))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(MenuAnchorView(anchor: anchor))
        .onHover { hover = $0 }
        .pointingHand()
        .help(help)
        .accessibilityLabel(help)
        .accessibilityHint(L10n.branchSwitchHint)
        #if DEBUG
        .onAppear { debugBranchOpen = show }
        .onChange(of: task.id) { debugBranchOpen = show }
        #endif
    }
}

/// The branch without its type (`feature/`, `fix/`…): the ticket number comes first. Other prefixes say something of
/// their own (`release/2.4`, a person's name) and stay.
func branchShortName(_ name: String) -> String {
    let types: Set = ["feature", "feat", "fix", "bugfix", "hotfix", "chore", "docs", "refactor", "test", "tests", "ci", "build", "perf", "style", "task"]
    guard let slash = name.firstIndex(of: "/"), types.contains(name[..<slash].lowercased()) else { return name }
    let rest = name[name.index(after: slash)...]
    return rest.isEmpty ? name : String(rest)
}

#if DEBUG
/// Debug channel `branchMenu`: as a click on the branch button.
@MainActor var debugBranchOpen: (() -> Void)?
#endif
