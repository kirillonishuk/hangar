import Foundation

/// A copy (worktree folder) an archived session left, to be wiped at `deadline` (decision HD-178). The folder stays in its
/// place until then; the same id sits in the copy's git dir, and only a match of the two allows the wipe.
/// Kept apart from tasks and projects: it holds all the removal needs.
public struct PendingRemoval: Codable, Identifiable, Equatable, Sendable {
    /// `removing`: saved before the folder is moved aside. `looked`: the last look at it there found no change; only then may it
    /// be deleted, and git's record goes first.
    public enum Stage: String, Codable, Sendable { case waiting, removing, looked }

    public var id: UUID
    public var projectId: UUID
    /// The sessions that left the folder; empty — nobody can bring it back.
    public var taskIds: [UUID]
    /// The chat's name, for messages.
    public var name: String
    /// nil: this Mac.
    public var host: String?
    /// The folder as the sessions name it, and its real path (symlinks resolved on its machine).
    public var path: String
    public var realPath: String
    public var mainFolder: String
    public var deadline: Date
    /// `Git.copyFingerprint` when the removal was agreed to.
    public var fingerprint: String
    /// It was locked by someone and the user agreed to remove it all the same.
    public var lockAgreed: Bool
    public var stage = Stage.waiting
    /// Why it was not wiped; the folder then stays until the user decides.
    public var keptReason: String?
    /// A kept one may go through on another try (the disk or git failed, the folder did not change).
    public var canRetry = false
    /// The kept folder is at `movedAside`: it could not be moved back.
    public var keptAside: Bool?

    public init(id: UUID, projectId: UUID, taskIds: [UUID], name: String, host: String?, path: String, realPath: String,
                mainFolder: String, deadline: Date, fingerprint: String, lockAgreed: Bool) {
        self.id = id
        self.projectId = projectId
        self.taskIds = taskIds
        self.name = name
        self.host = host
        self.path = path
        self.realPath = realPath
        self.mainFolder = mainFolder
        self.deadline = deadline
        self.fingerprint = fingerprint
        self.lockAgreed = lockAgreed
    }

    /// Where a kept folder is.
    public var folder: String { keptAside == true ? movedAside : realPath }
    /// Where the folder is moved just before it is deleted: its own name per removal, so no other folder is ever in the way.
    public var movedAside: String { realPath + "." + id.uuidString.lowercased() + ".hangar-removing" }

    /// Its folder is not at `path` for good (deleted from aside, or left there): another copy at `path` has a record of its own.
    public var isAside: Bool { stage == .looked || keptAside == true }

    /// What is left of the wait; never longer than `limit`, also when the clock was set back meanwhile.
    public func remaining(at now: Date, limit: TimeInterval) -> TimeInterval { min(max(deadline.timeIntervalSince(now), 0), limit) }
}

extension WorkspaceState {
    public func pendingRemoval(host: String?, path: String) -> PendingRemoval? {
        let key = worktreeKey(path)
        let here = pendingRemovals.filter { $0.host == host && (worktreeKey($0.path) == key || worktreeKey($0.realPath) == key) }
        return here.first { !$0.isAside } ?? here.first
    }

    /// A deleted session no longer waits for its folder. Its last one gone without the folder: the user declined deleting it.
    mutating func forgetRemovals(of task: UUID) {
        for i in pendingRemovals.indices { pendingRemovals[i].taskIds.removeAll { $0 == task } }
        pendingRemovals.removeAll { $0.taskIds.isEmpty && $0.stage == .waiting }
    }
}
