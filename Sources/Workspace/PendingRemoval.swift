import Foundation

/// A copy (worktree folder) an archived session left, to be wiped at `deadline` (decision HD-178). The folder stays in its
/// place until then; the same id sits in the copy's git dir, and only a match of the two allows the wipe.
/// Kept apart from tasks and projects: it holds all the removal needs.
public struct PendingRemoval: Codable, Identifiable, Equatable, Sendable {
    /// `removing`: saved before the folder is moved aside; from here on the disk tells where it is and whether it may go.
    public enum Stage: String, Codable, Sendable { case waiting, removing }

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
    /// Kept for good, and why: a chat asked for it back, something changed in it, the user declined deleting it. Never cleared,
    /// so nothing leads from here back to wiping: the record ends with a completed restore or «×».
    public private(set) var keptReason: KeptReason?
    /// The last attempt failed (the disk or git) and the folder did not change: «Повторить» clears it and tries again.
    public var failure: String?
    /// The kept folder is at `movedAside`: it could not be moved back, or git forgot it there.
    public var keptAside: Bool?
    /// Hangar made this branch for the copy, the copy is still on it and held nothing uncommitted: it goes too if it is unused (HD-205).
    public var branch: MadeBranch?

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
    /// Where the folder is moved for the last look, under a name of its own that no version of Hangar deletes. The suffix is
    /// longer than the tombstone's: a name with no room for that one is refused here, before git forgets the copy.
    public var movedAside: String { realPath + "." + id.uuidString.lowercased() + ".hangar-kept-aside" }
    /// Its name from the moment it is given up (`Git.giveUp`), the only one that is ever deleted.
    public var tombstone: String { realPath + "." + id.uuidString.lowercased() + ".hangar-removing" }

    /// Its folder left `path`, or was about to: another copy there has a record of its own.
    public var isAside: Bool { stage == .removing || keptAside == true }
    /// Nothing goes on by itself: refused or failed.
    public var isKept: Bool { keptReason != nil || failure != nil }

    public mutating func refuse(_ reason: KeptReason) { keptReason = reason }

    /// What is left of the wait; never longer than `limit`, also when the clock was set back meanwhile.
    public func remaining(at now: Date, limit: TimeInterval) -> TimeInterval { min(max(deadline.timeIntervalSince(now), 0), limit) }
}

/// Why a folder is kept: the kind, never finished text, so that the row speaks the language of the moment. In state.json one
/// string, `kind` or `kind:file`; one this version does not know is kept as it is.
public enum KeptReason: Codable, Equatable, Sendable {
    /// The chat was deleted without its copy, or the project removed.
    case declined
    /// Making it for a new chat was cut short, or the chat was closed meanwhile and something of its own is in it (HD-205).
    case halfMade
    case notACopy, noMark, changed, changedFile(String), forgotten, restoreFailed
    case unknown(String)

    private static let plain: [String: KeptReason] = ["declined": .declined, "halfMade": .halfMade, "notACopy": .notACopy, "noMark": .noMark, "changed": .changed,
                                                      "forgotten": .forgotten, "restoreFailed": .restoreFailed]
    private static let file = "changedFile:"

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self.plain[raw] ?? (raw.hasPrefix(Self.file) ? .changedFile(String(raw.dropFirst(Self.file.count))) : .unknown(raw))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .changedFile(let name): try c.encode(Self.file + name)
        case .unknown(let raw): try c.encode(raw)
        default: try c.encode(Self.plain.first { $0.value == self }?.key ?? "")
        }
    }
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
        declineRemovals { $0.taskIds.isEmpty }
    }

    /// The user keeps these folders. One that left its place keeps its record, refused: nothing else brings it back or says
    /// where it is (one already given up is deleted all the same).
    mutating func declineRemovals(_ which: (PendingRemoval) -> Bool) {
        pendingRemovals.removeAll { which($0) && !$0.isAside }
        for i in pendingRemovals.indices where which(pendingRemovals[i]) && pendingRemovals[i].keptReason == nil {
            pendingRemovals[i].refuse(.declined)
        }
    }
}
