import Foundation
import Workspace

/// «Удалить навсегда» (HD-192).
extension L10n {
    static var chatDeleted: String { s(.chatDeleted) }
    static var chatDeletedWithConversations: String { s(.chatDeletedWithConversations) }
    static var deletionInterrupted: String { s(.deletionInterrupted) }
    static var checkAgain: String { s(.checkAgain) }
    static var oneConversation: String { s(.oneConversation) }
    static func conversationCount(_ n: Int) -> String { count(n, .conversationCountOne, .conversationCountFew, .conversationCountMany) }
    static func moreCount(_ n: Int) -> String { f(.moreCount, Int32(clamping: n)) }
    static func fileSize(_ n: Int64) -> String { n.formatted(.byteCount(style: .file).locale(Locale(identifier: resolve(language).rawValue))) }
    static func deleteConversations(_ size: String?) -> String { size.map { f(.deleteConversationsSize, $0) } ?? s(.deleteConversations) }
    static func deleteOthers(_ n: Int, resumed: Bool, _ size: String?) -> String {
        let n = Int32(clamping: n)
        guard let size else { return f(resumed ? .deleteResumed : .deleteOthers, n) }
        return f(resumed ? .deleteResumedSize : .deleteOthersSize, n, size)
    }
    static var deleteFreesSpace: String { s(.deleteFreesSpace) }
    static var deleteCloseOthers: String { s(.deleteCloseOthers) }
    static var deleteConversationsStay: String { s(.deleteConversationsStay) }
    static var deleteMemoryStays: String { s(.deleteMemoryStays) }
    static var deletePartial: String { s(.deletePartial) }
    static func deleteSubChats(_ n: Int) -> String { count(n, .deleteSubChatsOne, .deleteSubChatsFew, .deleteSubChatsMany) }
    static func deleteSharedCopy(_ chat: String) -> String { f(.deleteSharedCopy, chat) }
    static var deleteStays: String { s(.deleteStays) }
    static var deleteChanged: String { s(.deleteChanged) }
    static var deletingCopy: String { s(.deletingCopy) }
    static var movingConversations: String { s(.movingConversations) }
    static var checkingConversations: String { s(.checkingConversations) }
    static var askingClaude: String { s(.askingClaude) }
    static func deleteRefused(_ chat: String) -> String { f(.deleteRefused, chat) }
    static var deleteCopyWaits: String { s(.deleteCopyWaits) }
    static var deleteCopyKept: String { s(.deleteCopyKept) }
    static var deleteFailed: String { s(.deleteFailed) }
    static var deleteAllBack: String { s(.deleteAllBack) }
    static var deleteSomeLeft: String { s(.deleteSomeLeft) }
    static func deleteCopyAway(_ host: String) -> String { f(.deleteCopyAway, host) }
    static func deleteCopyKeptAway(_ host: String) -> String { f(.deleteCopyKeptAway, host) }
    static var deleteCopyGone: String { s(.deleteCopyGone) }

    static func removalFailed(_ error: ChatRemovalError) -> String {
        switch error {
        case .files(.changed(let p)): f(.failChanged, p)
        case .files(.noPermission(let p)): f(.failPermission, p)
        case .files(let other): f(.failFile, path(other))
        case .state(let why): f(.failState, why)
        case .trash(let why): f(.failTrash, why)
        case .takenBack: s(.failTaken)
        }
    }

    /// Why a conversation stays: in its row, and the whole of it for the tooltip.
    static func stays(_ why: StayReason) -> (short: String, full: String) {
        func both(_ short: Key, _ full: Key) -> (String, String) { (s(short), s(full)) }
        func one(_ text: String) -> (String, String) { (text, text) }
        func file(_ short: Key, _ p: String) -> (String, String) { (s(short), s(short) + ": " + p) }
        return switch why {
        case .otherChat(let name): one(f(.stayOtherChat, name))
        case .recent: both(.stayRecent, .stayRecentFull)
        case .usedSince: one(s(.stayUsedSince))
        case .running: both(.stayRunning, .stayRunningFull)
        case .unknownIfRunning: both(.stayUnknown, .stayUnknownFull)
        case .copying: both(.stayCopying, .stayCopyingFull)
        case .files(.symlink(let p)): file(.stayLink, p)
        case .files(.unreadable(let p)): file(.stayUnreadable, p)
        case .files(let other): file(.stayUnchecked, path(other))
        case .notFound: one(s(.stayNotFound))
        case .onlyLookedAt: both(.stayLooked, .stayLookedFull)
        case .oddId: both(.stayOddId, .stayOddIdFull)
        case .codex: one(s(.stayCodex))
        case .onServer: one(s(.stayServer))
        case .folderUnknown: both(.stayFolderUnknown, .stayFolderUnknownFull)
        case .notAllowed: one(s(.stayNotAllowed))
        }
    }

    private static func path(_ e: ChatFilesError) -> String {
        switch e {
        case .symlink(let p), .unreadable(let p), .changed(let p), .otherVolume(let p), .noPermission(let p), .occupied(let p),
             .system(let p, _), .protected(let p): p
        }
    }
}
