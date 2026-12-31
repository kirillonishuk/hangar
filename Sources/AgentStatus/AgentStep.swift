import Foundation

/// The agent's last finished action (PostToolUse, HD-204), cut down before it leaves the hook: a file's name, or a command's first
/// words from a closed list. Never the input itself: it may hold a key.
public struct AgentStep: Codable, Equatable, Sendable {
    /// `other`: something that has no words here (an MCP tool), so what came before it is no longer the last action.
    public enum Kind: String, Codable, Sendable { case edit, read, command, search, web, other }

    public var kind: Kind
    public var detail: String?

    public init(kind: Kind, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(kind: Kind(rawValue: try c.decode(String.self, forKey: .kind)) ?? .other, detail: try c.decodeIfPresent(String.self, forKey: .detail))
    }

    /// Trust boundary: the wire's detail must be what this very file would have made of it, else only the kind stays.
    public var validated: AgentStep {
        let same: String? = switch kind {
        case .edit, .read: stepFileName(detail)
        case .command: commandWords(detail)
        case .search, .web, .other: nil
        }
        return AgentStep(kind: kind, detail: same == detail ? same : nil)
    }
}

/// nil: the tool says nothing about the work (a to-do list, a subagent's launch), so the last action stays.
/// `failed`: only a command counts, it did run; an edit that failed changed nothing.
public func finishedStep(tool: String?, input: Any?, failed: Bool = false) -> AgentStep? {
    guard let tool, tool.utf8.count <= 128 else { return nil }
    let input = input as? [String: Any]
    let step: AgentStep? = switch tool {
    case "Edit", "Write", "MultiEdit": AgentStep(kind: .edit, detail: stepFileName(input?["file_path"] as? String))
    case "NotebookEdit": AgentStep(kind: .edit, detail: stepFileName(input?["notebook_path"] as? String))
    case "Read": AgentStep(kind: .read, detail: stepFileName(input?["file_path"] as? String))
    case "Bash", "PowerShell": AgentStep(kind: .command, detail: commandWords(input?["command"] as? String))
    case "Glob", "Grep": AgentStep(kind: .search)
    case "WebFetch", "WebSearch": AgentStep(kind: .web)
    default: tool.hasPrefix("mcp__") ? AgentStep(kind: .other) : nil
    }
    return failed && step?.kind != .command ? nil : step
}

/// The last component of a path as one line of visible text, at most 64 characters.
func stepFileName(_ path: String?) -> String? {
    guard let last = path?.split(separator: "/").last, last != ".", last != ".." else { return nil }
    var clean = String.UnicodeScalarView()
    for u in last.unicodeScalars.prefix(256) {
        switch u.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: continue
        default: clean.append(u)
        }
    }
    let name = String(clean).trimmingCharacters(in: .whitespaces).prefix(64)
    return name.isEmpty ? nil : String(name)
}

/// What of a command is safe to show: the program and its subcommand, each only from the lists below, or the name of a script
/// it starts with. An argument, a variable (`TOKEN=… cmd`) or an unknown word never gets out, so a secret cannot.
func commandWords(_ command: String?) -> String? {
    guard let command else { return nil }
    var rest = command.prefix(4096)
    // «cd …&& npm test» is about npm.
    for _ in 0..<3 {
        guard let m = rest.prefixMatch(of: #/\s*cd\s+("[^"]*"|'[^']*'|[^\s;&|"']+)\s*(&&|;)\s*/#) else { break }
        rest = rest[m.range.upperBound...]
    }
    let words = rest.drop(while: \.isWhitespace).prefix { !$0.isNewline }.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true).map(String.init)
    guard let first = words.first, let program = first.split(separator: "/").last.map(String.init) else { return nil }
    func isScript(_ s: String) -> Bool {
        s.utf8.count <= 40 && s.wholeMatch(of: #/[A-Za-z][A-Za-z_-]*\.(sh|py|js|mjs|ts|rb|pl)/#) != nil
    }
    guard let subcommands = commandTable[program] else { return isScript(program) ? program : nil }
    guard words.count > 1 else { return program }
    let named = runsScripts.contains(program)
    guard subcommands.contains(words[1]) || named && program != "npm" && isScriptName(words[1]) else { return program }
    let two = "\(program) \(words[1])"
    return named && words[1] == "run" && words.count > 2 && isScriptName(words[2]) ? "\(two) \(words[2])" : two
}

/// The name of a project's own script or target, a short word: nothing that looks like a key or a token.
private func isScriptName(_ s: String) -> Bool {
    guard s.utf8.count <= 24, s.wholeMatch(of: #/[A-Za-z][A-Za-z0-9]*([:_-][A-Za-z0-9]+)*/#) != nil, s.filter(\.isNumber).count <= 2 else { return false }
    let low = s.lowercased()
    return !["sk-", "sk_", "pk-", "pk_", "rk_", "ghp_", "gho_", "ghs_", "xox", "akia", "eyj"].contains { low.hasPrefix($0) }
}

private let runsScripts: Set<String> = ["npm", "pnpm", "yarn", "bun", "make"]

/// `npm run …`: names every project uses.
private let scriptNames: Set<String> = ["test", "build", "lint", "dev", "start", "typecheck", "check", "format", "e2e", "preview", "watch"]
private let packageManager: Set<String> = scriptNames.union(["run", "install", "ci", "add", "remove", "update", "audit", "exec", "outdated"])

/// Program → the subcommands worth naming.
private let commandTable: [String: Set<String>] = [
    "git": ["add", "commit", "status", "diff", "log", "show", "push", "pull", "fetch", "merge", "rebase", "checkout", "switch", "branch", "stash",
            "restore", "reset", "clone", "blame", "grep", "worktree", "tag", "cherry-pick", "revert"],
    "gh": ["pr", "issue", "run", "repo", "release", "workflow", "api"],
    "npm": packageManager, "pnpm": packageManager, "yarn": packageManager, "bun": packageManager,
    "npx": [], "node": [], "deno": ["test", "run", "lint", "fmt", "check"], "tsc": [], "eslint": [], "prettier": [], "vitest": [], "jest": [],
    "playwright": ["test"],
    "swift": ["build", "test", "run", "package"], "xcodebuild": ["test", "build"], "swiftlint": [], "swiftformat": [],
    "cargo": ["build", "test", "run", "check", "clippy", "fmt", "add"], "go": ["build", "test", "run", "vet", "mod", "fmt"],
    "python": [], "python3": [], "pytest": [], "ruff": ["check", "format"], "mypy": [], "pip": ["install"], "pip3": ["install"],
    "uv": ["sync", "run", "add", "pip"], "poetry": ["install", "run", "add"], "ruby": [], "bundle": ["install", "exec"], "rake": [], "rspec": [],
    "php": [], "composer": ["install", "update", "require"], "phpunit": [],
    "make": ["test", "build", "lint", "clean", "install"], "cmake": [], "ninja": [], "gradle": ["build", "test"], "gradlew": ["build", "test"],
    "mvn": ["test", "package", "install"], "dotnet": ["build", "test", "run"], "java": [], "flutter": ["test", "build", "run"], "dart": ["test"],
    "docker": ["build", "compose", "run", "ps", "logs", "exec", "pull", "push"], "docker-compose": ["up", "down", "build", "logs"],
    "kubectl": ["get", "apply", "logs", "describe"], "terraform": ["plan", "apply", "init", "validate"],
    "ls": [], "cat": [], "head": [], "tail": [], "sed": [], "awk": [], "grep": [], "rg": [], "find": [], "wc": [], "sort": [], "tree": [], "diff": [],
    "mkdir": [], "cp": [], "mv": [], "rm": [], "touch": [], "chmod": [], "ln": [], "tar": [], "unzip": [], "du": [], "ps": [],
    "curl": [], "wget": [], "ssh": [], "scp": [], "rsync": [], "jq": [], "sqlite3": [], "psql": [], "mysql": [], "redis-cli": [], "echo": [], "sleep": [],
]

/// Steps come many times a second: the first shows at once, then at most one change of the screen per `interval` (HD-204).
public struct StepQueue: Equatable, Sendable {
    public enum Next: Equatable, Sendable {
        case nothing
        case publish
        /// Nothing is planned yet: publish once after this long.
        case wait(TimeInterval)
    }

    static let interval: TimeInterval = 1
    public private(set) var steps: [UUID: AgentStep] = [:]
    private var published = Date.distantPast
    private var planned = false

    public init() {}

    public mutating func note(_ leaf: UUID, _ step: AgentStep, now: Date) -> Next {
        let new = step.kind == .other ? nil : step
        guard steps[leaf] != new else { return .nothing }
        steps[leaf] = new
        guard !planned else { return .nothing }
        let gone = now.timeIntervalSince(published)
        // A clock set back must not hold the screen for good.
        if gone < 0 || gone >= Self.interval { published = now; return .publish }
        planned = true
        return .wait(Self.interval - gone)
    }

    public mutating func waited(now: Date) {
        planned = false
        published = now
    }

    /// The turn is over or another began. False — there was no step.
    public mutating func clear(_ leaf: UUID) -> Bool { steps.removeValue(forKey: leaf) != nil }

    public mutating func retain(_ live: Set<UUID>) { steps = steps.filter { live.contains($0.key) } }
}
