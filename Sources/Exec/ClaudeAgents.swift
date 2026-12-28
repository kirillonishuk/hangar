import AgentStatus
import Foundation

/// A claude session running on this Mac, whoever started it.
public struct RunningClaude: Equatable, Sendable {
    public var pid: Int32
    public var session: String
    public init(pid: Int32, session: String) { self.pid = pid; self.session = session }
}

/// `claude agents --json` (an array with `pid` and `sessionId`), after whatever the login shell printed. nil — anything
/// else, down to one entry that can't be read: «unknown», never «nobody runs» (HD-192).
public func runningClaudes(_ output: String) -> [RunningClaude]? {
    let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
    for (n, line) in lines.enumerated() where line.hasPrefix("[") {
        let text = lines[n...].joined(separator: "\n")
        guard let list = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any] else { continue }
        var out: [RunningClaude] = []
        for entry in list {
            guard let o = entry as? [String: Any], let pid = (o["pid"] as? NSNumber)?.int32Value, pid > 1,
                  let session = validSessionId(o["sessionId"] as? String) else { return nil }
            out.append(RunningClaude(pid: pid, session: session))
        }
        return out
    }
    return nil
}
