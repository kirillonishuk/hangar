import Exec
import Foundation
import Git
import Workspace

/// What removing a copy (worktree folder) would lose; shared by delete and archive (HD-057, HD-178).
struct WorktreeCheck: Equatable {
    /// The folder is gone; git's record of it may still hold a lock or a commit.
    var missing = false
    /// `Git.dirtyFingerprint`: which uncommitted paths, and their content, the check saw.
    var changes: [String: String] = [:]
    /// Files outside git, ones the main folder does not have first (`Git.ignoredAtRisk`).
    var ignored: [String] = []
    /// What git itself holds only here.
    var own = CopyRisks()

    var isClean: Bool { changes.isEmpty && ignored.isEmpty && own == CopyRisks() }

    /// Nothing here at risk beyond `accepted` (HD-154): the same or less is covered; a new or further changed uncommitted
    /// path, a new name of any kind, another commit, operation or lock is not.
    func isCovered(by accepted: WorktreeCheck?) -> Bool {
        let ok = accepted ?? WorktreeCheck()
        func same(_ now: String?, _ then: String?) -> Bool { now == nil || now == then }
        return changes.allSatisfy { ok.changes[$0.key] == $0.value } && Set(ignored).isSubset(of: ok.ignored)
            && Set(own.hidden).isSubset(of: ok.own.hidden) && Set(own.submodules).isSubset(of: ok.own.submodules)
            && Set(own.unchecked).isSubset(of: ok.own.unchecked) && Set(own.nested).isSubset(of: ok.own.nested) && same(own.looseCommit, ok.own.looseCommit)
            && same(own.operation, ok.own.operation) && same(own.lock, ok.own.lock)
    }

    /// Every risk by name; `header` is over what gets wiped.
    @MainActor func text(header: String) -> String {
        // A nested repository also shows as one untracked folder.
        let files = changes.keys.filter { !own.nested.contains($0.hasSuffix("/") ? String($0.dropLast()) : $0) }.sorted()
        let wiped = [(files, L10n.riskUncommitted), (ignored, L10n.riskIgnored), (own.hidden, L10n.riskHidden),
                     (own.submodules, L10n.riskSubmodules), (own.unchecked, L10n.riskUnchecked), (own.nested, L10n.riskNested)]
            .filter { !$0.0.isEmpty }.map { $0.1(riskNames($0.0)) } + [own.operation.map(L10n.riskOperation)].compactMap { $0 }
        var lines = wiped.isEmpty ? [] : [([header] + wiped.map { "• " + $0 }).joined(separator: "\n")]
        if let commit = own.looseCommit { lines.append(L10n.riskSaved(Git.savedBranch(for: commit))) }
        if let lock = own.lock { lines.append(lock.isEmpty ? L10n.riskLockedNoReason : L10n.riskLocked(lock)) }
        return lines.joined(separator: "\n\n")
    }

    /// The same for the CLI and MCP.
    var summary: [String] {
        let lists = [("uncommitted files", changes.keys.sorted()), ("ignored files", ignored), ("edits hidden from git", own.hidden),
                     ("commits or stashes of submodules", own.submodules), ("submodules that could not be checked", own.unchecked), ("work in nested checkouts", own.nested)]
        return lists.filter { !$0.1.isEmpty }.map { "\($0.0) (\($0.1.prefix(5).joined(separator: ", "))\($0.1.count > 5 ? ", …" : ""))" }
            + [own.operation.map { "an unfinished \($0)" }, own.looseCommit.map { "commits on no branch (kept as \(Git.savedBranch(for: $0)))" },
               own.lock.map { "a lock\($0.isEmpty ? "" : " (\($0))")" }].compactMap { $0 }
    }
}

/// Up to 5 names, then how many more.
@MainActor func riskNames(_ names: [String], limit: Int = 5) -> String {
    names.prefix(limit).joined(separator: ", ") + (names.count > limit ? " " + L10n.riskMore(names.count - limit) : "")
}

/// Everything one archive would lose or stop, its sub-chats included (HD-178).
struct ArchiveRisks: Equatable {
    /// The copies nobody stays in, by path.
    var copies: [String: WorktreeCheck] = [:]
    /// Tabs whose agent is mid-task, with the chat's name.
    var agents: [UUID: String] = [:]
    /// Terminals with a program running, with its name (HD-194).
    var programs: [UUID: String] = [:]
    /// Files with text not saved in an editor or a diff: lost at once, undo has nothing to bring back.
    var unsaved: Set<String> = []

    /// `--force` / `force: true` says yes to files and agents only: unsaved text can't come back, a lock is someone's word (HD-178).
    var beyondForce: Bool { !unsaved.isEmpty || copies.values.contains { $0.own.lock != nil } }
    var forced: ArchiveRisks {
        var ok = self
        ok.unsaved = []
        for path in ok.copies.keys { ok.copies[path]?.own.lock = nil }
        return ok
    }

    func isCovered(by accepted: ArchiveRisks?) -> Bool {
        copies.allSatisfy { $0.value.isCovered(by: accepted?.copies[$0.key]) } && Set(agents.keys).isSubset(of: Set((accepted?.agents ?? [:]).keys))
            && Set(programs.keys).isSubset(of: Set((accepted?.programs ?? [:]).keys))
            && unsaved.isSubset(of: accepted?.unsaved ?? [])
    }

    var summary: String {
        let names = unsaved.map { ($0 as NSString).lastPathComponent }.sorted()
        return ((names.isEmpty ? [] : ["unsaved text in \(names.joined(separator: ", "))"])
            + (agents.isEmpty ? [] : ["a working agent (\(Set(agents.values).sorted().joined(separator: ", ")))"])
            + (programs.isEmpty ? [] : programs.values.contains(unknownProgram) ? ["whatever runs in its terminals (could not check)"] : ["a running program (\(Set(programs.values).sorted().joined(separator: ", ")))"])
            + copies.sorted { $0.key < $1.key }.flatMap { path, check in
                check.summary.map { copies.count > 1 ? "\($0) in \(path)" : $0 }
            }).joined(separator: "; ")
    }
}

/// `runner`: the project's machine. Throws when the check itself fails (host down, git error).
/// Reinstallable folders and setup's identical copies of main-folder files are not at risk (`Git.ignoredAtRisk`).
func checkWorktree(_ path: String, git: Git, runner: Runner) async throws -> WorktreeCheck {
    guard try await isDirectory(path, runner: runner) else {
        return WorktreeCheck(missing: true, own: try await git.copyRisks(path: path))
    }
    var own = try await git.copyRisks(path: path)
    var check = WorktreeCheck(changes: try await git.dirtyFingerprint(path: path), ignored: try await git.ignoredFiles(path: path) + own.ignoredInSubmodules)
    own.ignoredInSubmodules = []
    if !check.ignored.isEmpty { check.ignored = try await git.ignoredAtRisk(check.ignored, worktree: path, top: try await git.toplevel()) }
    check.own = own
    return check
}

extension AppState {
    /// What stopping these chats' tabs loses. `caller`: the tab whose agent asks for the archive itself.
    func noteTabs(of chats: [HangarTask], in risks: inout ArchiveRisks, caller: UUID? = nil) {
        for chat in chats {
            for leaf in chat.allLeaves where leaf.kind == .editor { risks.unsaved.formUnion(editorUnsaved?(leaf.id) ?? []) }
            if let path = diffUnsavedPath?(chat.id) { risks.unsaved.insert(path) }
        }
        risks.agents.merge(midTaskAgents(of: chats).filter { $0.key != caller }) { $1 }
        risks.programs = runningPrograms(among: chats.flatMap(\.allLeaves).filter { $0.id != caller })
    }

    /// The question's text: what undo can't bring back first. `task`: the chat being archived; other copies are named.
    func riskText(_ risks: ArchiveRisks, of task: HangarTask) -> String {
        var parts: [String] = []
        if !risks.unsaved.isEmpty { parts.append(L10n.riskUnsaved(riskNames(risks.unsaved.map { ($0 as NSString).lastPathComponent }.sorted()))) }
        if !risks.agents.isEmpty { parts.append(L10n.riskAgent(riskNames(Set(risks.agents.values).sorted()))) }
        if !risks.programs.isEmpty { parts.append(programsLine(Set(risks.programs.values).sorted())) }
        func owner(_ path: String) -> HangarTask? {
            state.tasks.first { t in if case .worktree(path, _, _) = t.mode { t.id == task.id } else { false } }
                ?? state.tasks.first { t in if case .worktree(path, _, _) = t.mode { !t.archived } else { false } }
        }
        let copies = risks.copies.filter { !$0.value.isClean }.map { (path: $0.key, check: $0.value, owner: owner($0.key)) }
            .sorted { ($0.owner?.id == task.id ? 0 : 1, $0.path) < ($1.owner?.id == task.id ? 0 : 1, $1.path) }
        for copy in copies {
            let header = copy.owner.map { $0.id == task.id ? L10n.riskGoesLater : L10n.riskGoesLaterIn($0.name) } ?? L10n.riskGoesLater
            parts.append(copy.check.text(header: header))
        }
        return parts.joined(separator: "\n\n")
    }
}
