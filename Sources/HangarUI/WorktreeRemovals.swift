import Exec
import Foundation
import Git
import Observation
import Workspace

/// Worktree folders being deleted (HD-132) and ones left in place (HD-178), shown over the chat area. A failure or a kept
/// folder stays until it succeeds or is dismissed.
@MainActor @Observable final class WorktreeRemovals {
    struct Item: Identifiable, Equatable {
        let id: UUID
        /// The chat's name, or the folder's for a leftover found at launch.
        let name: String
        /// Where the folder is now: «Показать в Finder».
        var path: String
        /// On this Mac: Finder can show it.
        let local: Bool
        var failure: String?
        /// false: left in its place on purpose, `failure` says why (HD-178).
        var canRetry = true
        /// Visible only after `delay`, so a quick removal never flashes; a failure shows at once.
        var shown = false
    }

    private(set) var items: [Item] = []
    @ObservationIgnored private var retries: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private var dismissals: [UUID: @MainActor () -> Void] = [:]
    /// Folders being checked and moved aside (host + `worktreeKey`): a restore, delete or archive of one waits.
    @ObservationIgnored private var moving: [String: [CheckedContinuation<Void, Never>]] = [:]
    @ObservationIgnored private let delay: TimeInterval
    /// Runs the show item after the delay (tests run it by hand).
    @ObservationIgnored private let schedule: (TimeInterval, DispatchWorkItem) -> Void

    init(delay: TimeInterval = 0.4,
         schedule: @escaping (TimeInterval, DispatchWorkItem) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }) {
        self.delay = delay
        self.schedule = schedule
    }

    var visible: [Item] { items.filter(\.shown) }

    func begin(name: String, path: String, local: Bool) -> UUID {
        let id = UUID()
        items.append(Item(id: id, name: name, path: path, local: local))
        schedule(delay, DispatchWorkItem { [weak self] in self?.update(id) { $0.shown = true } })
        return id
    }

    /// A folder left in its place; `dismissed` runs on «×».
    func keep(_ id: UUID, name: String, path: String, local: Bool, reason: String, retry: (@MainActor () -> Void)?,
              dismissed: @escaping @MainActor () -> Void) {
        items.removeAll { $0.id == id }
        items.append(Item(id: id, name: name, path: path, local: local, failure: reason, canRetry: retry != nil, shown: true))
        retries[id] = retry
        dismissals[id] = dismissed
    }

    func finish(_ id: UUID) {
        items.removeAll { $0.id == id }
        retries[id] = nil
        dismissals[id] = nil
    }

    func fail(_ id: UUID, _ message: String, retry: @escaping @MainActor () -> Void) {
        retries[id] = retry
        update(id) { $0.failure = message; $0.shown = true }
    }

    /// Back to «Удаление…» and runs the step that failed again.
    func retry(_ id: UUID) {
        guard let again = retries.removeValue(forKey: id) else { return }
        update(id) { $0.failure = nil }
        again()
    }

    /// «×»: forgotten here; a folder moved aside goes at the next launch, a kept one stays.
    func dismiss(_ id: UUID) {
        guard items.first(where: { $0.id == id })?.failure != nil else { return }
        let dismissed = dismissals[id]
        finish(id)
        dismissed?()
    }

    func startMoving(_ key: String) {
        if moving[key] == nil { moving[key] = [] }
    }

    func doneMoving(_ key: String) {
        moving.removeValue(forKey: key)?.forEach { $0.resume() }
    }

    func isMoving(_ key: String) -> Bool { moving[key] != nil }

    /// Returns once `key` is not being moved aside (at once when it isn't).
    func untilMoved(_ key: String) async {
        // Again after each wait: another waiter may have started its own turn.
        while moving[key] != nil { await withCheckedContinuation { moving[key, default: []].append($0) } }
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }
}

/// The key `WorktreeRemovals` tracks a folder by: its machine and its place.
func removalKey(host: String?, path: String) -> String { (host ?? "") + ":" + worktreeKey(host == nil ? realPath(path) : path) }

extension AppState {
    /// Deletes a folder already moved aside: done → the item goes; failed → it stays with «Повторить» (delete again).
    func deleteTombstoneTracked(_ tomb: String, item id: UUID, runner: Runner, done: @escaping @MainActor () -> Void = {}) async {
        do {
            try await deleteTombstone(tomb, runner: runner)
            worktreeRemovals.finish(id)
            done()
        } catch {
            worktreeRemovals.fail(id, error.localizedDescription) { [weak self] in
                Task { await self?.deleteTombstoneTracked(tomb, item: id, runner: runner, done: done) }
            }
        }
    }
}
