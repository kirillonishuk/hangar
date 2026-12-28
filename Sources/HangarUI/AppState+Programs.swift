import Exec
import Foundation
import Workspace

/// What closing a terminal would stop (HD-194): asked only at that moment, never polled.
extension AppState {
    /// By leaf. Not the agent of an agent tab, nor one run by hand in a shell whose hooks report it: those have their own question.
    func runningPrograms(among leaves: [Leaf]) -> [UUID: String] {
        let shells = leaves.filter { $0.kind == .shell }
        guard !shells.isEmpty else { return [:] }
        let running = probePrograms()
        return shells.reduce(into: [:]) { found, leaf in
            guard let program = running[leaf.id] else { return }
            if let agent = statuses.status(leaf.id).shellPid, program.pids.contains(agent) { return }
            found[leaf.id] = program.name
        }
    }

    /// The names, in the order of the tabs.
    func runningPrograms(in leaves: [Leaf]) -> [String] {
        let running = runningPrograms(among: leaves)
        return leaves.compactMap { running[$0.id] }
    }

    func runningPrograms(of chats: [HangarTask]) -> [String] { runningPrograms(in: chats.flatMap(\.allLeaves)) }

    /// A paragraph for a question about something else; empty when nothing runs.
    func programsStop(_ names: [String]) -> String { names.isEmpty ? "" : "\n\n" + L10n.riskProgram(riskNames(names)) }
}

extension HangarTask {
    /// Every pane of its tabs, then the bottom terminal.
    var allLeaves: [Leaf] { tabs.flatMap(\.root.leaves) + [drawer.leaf].compactMap { $0 } }
}
