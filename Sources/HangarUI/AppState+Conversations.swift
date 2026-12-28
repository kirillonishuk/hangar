import AgentStatus
import Exec
import Foundation
import Workspace

/// Which conversations belong to a chat, and where each began (HD-192).
extension AppState {
    /// A hook of the tab's own agent in conversation `id`. `before`: the tab as it was before this hook.
    /// The list grows only on a prompt, so a conversation looked at through `/resume` and left is never the chat's.
    func noteConversation(_ id: String, before leaf: Leaf, kind: HookKind, source: String?) {
        guard let taskId = location(ofLeaf: leaf.id)?.task, let task = state.tasks.first(where: { $0.id == taskId }) else { return }
        let agent: ChatConversation.Agent = leaf.kind == .codex ? .codex : .claude
        func add(_ origin: ChatConversation.Origin?) {
            guard task.conversation(agent, id) == nil else { return }
            perform { $0.recordConversation(taskId: taskId, ChatConversation(agent: agent, id: id, origin: origin)) }
        }
        let start = conversationStarts[leaf.id]
        switch kind {
        case .sessionStart:
            guard start?.id != id else { return }
            switch source {
            case "clear", "fork": conversationStarts[leaf.id] = (id, id != leaf.agentSessionId ? .here : nil)
            case "compact":
                // The same conversation goes on, whatever id it has now: a resumed one never becomes «begun here».
                let old = leaf.agentSessionId
                let listed = old.flatMap { task.conversation(agent, $0) }
                let origin = listed.map(\.origin) ?? (start?.id == old ? start?.origin : nil)
                conversationStarts[leaf.id] = (id, origin)
                if listed != nil { add(origin) }  // it may go on for hours without another prompt
            case "resume": conversationStarts[leaf.id] = (id, .resumed)
            default: conversationStarts[leaf.id] = (id, nil)
            }
        case .prompt, .codexNotify: add(start?.id == id ? start?.origin : nil)
        default: break
        }
    }

    /// The tab's conversation as its chat's list has it; nil — nothing is known to have been said in it here.
    func listedConversation(_ id: String, of leafId: UUID) -> ChatConversation? {
        guard let task = location(ofLeaf: leafId)?.task else { return nil }
        return state.tasks.first { $0.id == task }?.conversation(.claude, id)
    }

    /// `CLAUDE_CONFIG_DIR` was asked for and answered, so `claudeConfigDir` is where the conversations really are.
    var claudeFolderKnown: Bool { findAgentDirs == nil || integrationPathsCache != nil && !agentDirsSilent }

    /// Asks the login shell again when it has not answered yet.
    func learnClaudeFolder() async {
        guard !claudeFolderKnown else { return }
        integrationPathsCache = nil
        _ = await integrationFiles()
    }
}
