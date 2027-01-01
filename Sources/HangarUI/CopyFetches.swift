import Foundation
import Git

/// The fetch before a chat's own copy (HD-205). Chats made in quick succession share the one under way, so none waits longer than
/// one limit; the last of them closed, it is stopped.
@MainActor final class CopyFetches {
    enum Outcome { case done, failed(GitError), left }

    private struct Run {
        let id = UUID()
        let task: Task<Void, Never>
        var waiting: [UUID: CheckedContinuation<Outcome, Never>] = [:]
    }
    private var runs: [String: Run] = [:]

    /// `key`: the repository on its machine. `chat`: who waits, for `leave`.
    func fetch(_ remote: String, of git: Git, key: String, for chat: UUID, within limit: Int) async -> Outcome {
        let key = key + "\n" + remote
        if runs[key] == nil {
            runs[key] = Run(task: Task { [weak self] in
                let outcome = await Self.run(remote, of: git, within: limit)
                if !Task.isCancelled { self?.end(key, outcome) }
            })
        }
        return await withCheckedContinuation { runs[key]?.waiting[chat] = $0 }
    }

    func leave(_ chat: UUID) {
        for (key, run) in runs {
            guard let waiter = run.waiting[chat] else { continue }
            runs[key]?.waiting[chat] = nil
            if runs[key]?.waiting.isEmpty == true {
                run.task.cancel()
                runs[key] = nil
            }
            waiter.resume(returning: .left)
        }
    }

    private func end(_ key: String, _ outcome: Outcome) {
        let run = runs.removeValue(forKey: key)
        for waiter in run?.waiting.values ?? [:].values { waiter.resume(returning: outcome) }
    }

    private static func run(_ remote: String, of git: Git, within limit: Int) async -> Outcome {
        // The script keeps the limit by itself; the second one is for a server that stopped answering in the middle of it.
        let fetch = Task { try await git.fetch(remote: remote, within: limit) }
        let late = Task {
            try await Task.sleep(for: .seconds(limit + 4))
            fetch.cancel()
        }
        defer { late.cancel() }
        do {
            try await withTaskCancellationHandler { try await fetch.value } onCancel: { fetch.cancel() }
            return .done
        } catch let error as GitError {
            return .failed(error)
        } catch is CancellationError {
            return .failed(.slowFetch(remote))
        } catch {
            return .failed(GitError(args: ["fetch", remote], status: -1, stderr: "\(error)"))
        }
    }
}
