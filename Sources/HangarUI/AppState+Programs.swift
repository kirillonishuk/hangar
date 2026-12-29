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
            return Dictionary(uniqueKeysWithValues: shells.filter { local.contains($0.id) }.map { ($0.id, unknownProgram) })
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
        return names.contains(unknownProgram) ? [unknownProgram] : names
    }

    func runningPrograms(of chats: [HangarTask]) -> [String] { runningPrograms(in: chats.flatMap(\.allLeaves)) }

    /// Agents mid-task, also behind an open request (R5) or out of sight (HD-191), with the chat's name; one started by hand in the bottom terminal too.
    func midTaskAgents(of chats: [HangarTask]) -> [UUID: String] {
        chats.reduce(into: [:]) { found, chat in
            for leaf in chat.allLeaves where [.working, .waiting, .unknown].contains(state(ofLeaf: leaf.id)) { found[leaf.id] = chat.name }
        }
    }

    /// Paragraphs for the question about removing these chats; empty when nothing would stop.
    func workStops(of chats: [HangarTask]) -> String {
        let agents = Set(midTaskAgents(of: chats).values).sorted()
        return (agents.isEmpty ? "" : "\n\n" + L10n.riskAgent(riskNames(agents))) + programsStop(runningPrograms(of: chats))
    }

    var unsavedCount: Int { unsavedEditorFiles().count + (diffUnsaved?() ?? 0) }

    /// Whether ⌘Q asks, and about what: looked up once, so the question never speaks of less than the decision saw. A forced quit
    /// and a confirmed one never ask: nothing to look up.
    func quitDecision(creating: Bool, confirmed: Bool, asking: Bool, forced: Bool) -> QuitDecision {
        let risks = forced || confirmed ? QuitRisks()
            : QuitRisks(unsaved: unsavedCount, work: quitWork, programs: runningPrograms(of: state.tasks))
        return HangarUI.quitDecision(creating: creating, risks: risks, confirmed: confirmed, asking: asking, forced: forced)
    }

    /// A paragraph for a question about something else; empty when nothing runs.
    func programsStop(_ names: [String]) -> String { names.isEmpty ? "" : "\n\n" + programsLine(names) }
}

/// Stands for a program's name when the process table can't be read; `programName` never makes one like it.
let unknownProgram = "\0"

@MainActor func programsLine(_ names: [String]) -> String {
    names.contains(unknownProgram) ? L10n.programUnknown : L10n.riskProgram(riskNames(names))
}

/// Names in a question's title: with more, or long ones, it is cut before its end (`sheetTitleMaxLines`). The rest goes below.
let titleNames = 2

/// The question about programs alone.
@MainActor func programsQuestion(_ names: [String], title: (String) -> String, info: String) -> (message: String, info: String) {
    (title(riskNames(names, limit: titleNames)), info + (names.count > titleNames ? "\n\n" + L10n.riskProgram(names.joined(separator: ", ")) : ""))
}

public struct QuitRisks: Equatable, Sendable {
    var unsaved = 0
    var work = QuitWork()
    var programs: [String] = []
    var count: Int { unsaved + work.count + programs.count }

    /// nil when there is nothing to ask about.
    @MainActor var question: (message: String, info: String)? {
        guard unsaved > 0 else { return quitConfirmation(work, programs: programs) }
        return (L10n.editorUnsavedQuit(unsaved), L10n.editorUnsavedInfo + (work.count > 0 ? "\n\n" + L10n.quitWorkStops(work) : "")
            + (programs.isEmpty ? "" : "\n\n" + programsLine(programs)))
    }
}

extension HangarTask {
    /// Every pane of its tabs, then the bottom terminal.
    var allLeaves: [Leaf] { tabs.flatMap(\.root.leaves) + [drawer.leaf].compactMap { $0 } }
}
