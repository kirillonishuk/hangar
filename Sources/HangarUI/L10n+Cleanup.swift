import Foundation
import Workspace

/// Closed chats deleted by themselves (HD-192).
extension L10n {
    static var cleanupTitle: String { s(.cleanupTitle) }
    static var cleanupOffHint: String { s(.cleanupOffHint) }
    static var cleanupOnHint: String { s(.cleanupOnHint) }
    static var cleanupNotOn: String { s(.cleanupNotOn) }
    static var cleanupTurnOnAsk: String { s(.cleanupTurnOnAsk) }
    static var cleanupTurnOn: String { s(.cleanupTurnOn) }
    static var cleanupConversations: String { s(.cleanupConversations) }
    static var cleanupConversationsHint: String { s(.cleanupConversationsHint) }
    static var cleanupCounting: String { s(.cleanupCounting) }
    static var cleanupNever: String { s(.cleanupNever) }
    static var cleanupWarnsFirst: String { s(.cleanupWarnsFirst) }
    static var cleanupShow: String { s(.cleanupShow) }
    static var cleanupKeep: String { s(.cleanupKeep) }
    static var cleanupKeepNote: String { s(.cleanupKeepNote) }
    static var cleanupMovesNote: String { s(.cleanupMovesNote) }
    static var cleanupStayed: String { s(.cleanupStayed) }
    static func cleanupPeriod(_ p: CleanupPeriod?) -> String { p.map { f(.cleanupPeriodDays, Int32($0.rawValue)) } ?? s(.cleanupPeriodNever) }
    static func cleanupAsk(_ p: CleanupPeriod) -> String { f(.cleanupAsk, Int32(p.rawValue)) }
    static func cleanupNow(_ n: Int) -> String { n == 0 ? s(.cleanupNowNone) : count(n, .cleanupNowOne, .cleanupNowFew, .cleanupNowMany) }
    static func cleanupMove(_ size: String?) -> String { size.map { f(.cleanupMoveSize, $0) } ?? s(.cleanupMove) }
    static func cleanupOld(_ n: Int) -> String { f(.cleanupOld, Int32(clamping: n)) }
    static func cleanupTomorrow(_ n: Int) -> String { count(n, .cleanupTomorrowOne, .cleanupTomorrowFew, .cleanupTomorrowMany) }
    static func cleanupDone(_ r: CleanupReport) -> String {
        r.gone.isEmpty ? f(.cleanupNotDone, Int32(clamping: r.stayed.count)) : count(r.gone.count, .cleanupDoneOne, .cleanupDoneFew, .cleanupDoneMany)
    }

    /// What of a deleted chat is still there.
    static func cleanupLeft(_ g: CleanupReport.Gone) -> String {
        [g.branch.map { f(.cleanupBranchLeft, $0) }, g.conversationsLeft > 0 ? f(.cleanupConversationsLeft, Int32(clamping: g.conversationsLeft)) : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    static func cleanupStay(_ why: CleanupStay) -> String {
        let key: Key = switch why {
        case .open: .cleanupStayOpen
        case .early: .cleanupStayEarly
        case .pinned: .cleanupStayPinned
        case .kept: .cleanupStayKept
        case .resting: .cleanupStayResting
        case .server: .cleanupStayServer
        case .codex: .cleanupStayCodex
        case .shared: .cleanupStayShared
        case .busy: .cleanupStayBusy
        case .copy: .cleanupStayCopy
        case .copyWaits: .cleanupStayCopyWaits
        case .family: .cleanupStayFamily
        case .inUse: .cleanupStayInUse
        case .unanswered: .cleanupStayUnanswered
        case .unclear: .cleanupStayUnclear
        case .failed: .cleanupStayFailed
        }
        return s(key)
    }
}
