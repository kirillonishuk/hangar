import Exec
import Foundation
import Workspace

/// What closing a terminal would stop (HD-194): asked only at that moment, never polled.
extension AppState {
    /// By leaf. Not the agent of an agent tab, nor one run by hand in a shell whose hooks report it: those have their own question.
    func runningPrograms(among leaves: [Leaf]) -> [UUID: String] {
        let shells = leaves.filter { $0.kind == .shell }
        guard !shells.isEmpty else { return [:] }
        guard let running = probePrograms() else {  // can't tell: better ask than stop something silently
            let local = Set(state.tasks.filter { !$0.archived && project($0.projectId)?.host == nil }.flatMap(\.allLeaves).map(\.id))
            return Dictionary(uniqueKeysWithValues: shells.filter { local.contains($0.id) }.map { ($0.id, L10n.programUnknown) })
        }
        return shells.reduce(into: [:]) { found, leaf in
            guard let program = running[leaf.id] else { return }
            if let agent = statuses.status(leaf.id).shellPid, program.pids.contains(agent) { return }
            found[leaf.id] = program.name
        }
    }

    /// The names, in the order of the tabs.
    func runningPrograms(in leaves: [Leaf]) -> [String] {
        let running = runningPrograms(among: leaves)
        let names = leaves.compactMap { running[$0.id] }
        return names.contains(L10n.programUnknown) ? [L10n.programUnknown] : names
    }

    func runningPrograms(of chats: [HangarTask]) -> [String] { runningPrograms(in: chats.flatMap(\.allLeaves)) }

    /// Agents mid-task, also behind an open request (R5), with the chat's name; one started by hand in the bottom terminal too.
    func midTaskAgents(of chats: [HangarTask]) -> [UUID: String] {
        chats.reduce(into: [:]) { found, chat in
            for leaf in chat.allLeaves where [.working, .waiting].contains(state(ofLeaf: leaf.id)) { found[leaf.id] = chat.name }
        }
    }

    /// Paragraphs for the question about removing these chats; empty when nothing would stop.
    func workStops(of chats: [HangarTask]) -> String {
        let agents = Set(midTaskAgents(of: chats).values).sorted()
        return (agents.isEmpty ? "" : "\n\n" + L10n.riskAgent(riskNames(agents))) + programsStop(runningPrograms(of: chats))
    }

    /// Everything ⌘Q would lose or stop, looked up once: the decision to ask and the question speak of the same.
    func quitRisks() -> QuitRisks {
        QuitRisks(unsaved: unsavedEditorFiles().count + (diffUnsaved?() ?? 0), working: quitWorkingCount, programs: runningPrograms(of: state.tasks))
    }

    /// A paragraph for a question about something else; empty when nothing runs.
    func programsStop(_ names: [String]) -> String { names.isEmpty ? "" : "\n\n" + L10n.riskProgram(riskNames(names)) }
}

struct QuitRisks: Equatable {
    var unsaved = 0, working = 0
    var programs: [String] = []
    var count: Int { unsaved + working + programs.count }

    /// nil when there is nothing to ask about.
    @MainActor var question: (message: String, info: String)? {
        guard unsaved > 0 else { return quitConfirmation(working: working, programs: programs) }
        return (L10n.editorUnsavedQuit(unsaved), L10n.editorUnsavedInfo + (programs.isEmpty ? "" : "\n\n" + L10n.riskProgram(riskNames(programs))))
    }
}

extension HangarTask {
    /// Every pane of its tabs, then the bottom terminal.
    var allLeaves: [Leaf] { tabs.flatMap(\.root.leaves) + [drawer.leaf].compactMap { $0 } }
}
