import CryptoKit
import Foundation

/// A hook's JSON, also when it was cut (the readers stop at 1 MiB, a server's at 256 KiB): then only its leading complete
/// top-level members, so a value is never taken from inside a string.
struct HookPayload {
    var object: [String: Any]
    /// nil — cut before anything told whose event it is. Claude writes `agent_id` before `tool_name` (HD-181, checked live).
    var ownerKnown: Bool

    /// No payload at all is an event without details, as before.
    init(_ data: Data?) {
        guard let data, !data.isEmpty else { (object, ownerKnown) = ([:], true); return }
        if let whole = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { (object, ownerKnown) = (whole, true); return }
        let (members, cutKey) = leadingMembers(data)
        object = members
        ownerKnown = [object["agent_id"], object["tool_name"]].contains { $0 != nil } || cutKey == "tool_name" || cutKey == "tool_input"
    }
}

/// The complete members at the start of a cut JSON object, and the key whose value the cut hit.
func leadingMembers(_ data: Data) -> (members: [String: Any], cutKey: String?) {
    var depth = 0, inString = false, escaped = false
    var end = 0, stringStart = 0, key: Range<Int>?, afterColon = false
    let bytes = [UInt8](data)
    scan: for (i, b) in bytes.enumerated() {
        if inString {
            if escaped { escaped = false } else if b == UInt8(ascii: "\\") { escaped = true } else if b == UInt8(ascii: "\"") {
                inString = false
                if depth == 1, !afterColon { key = stringStart..<(i + 1) }
            }
            continue
        }
        switch b {
        case UInt8(ascii: "\""): (inString, stringStart) = (true, i)
        case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1
        case UInt8(ascii: "}"), UInt8(ascii: "]"):
            depth -= 1
            if depth == 0 { break scan }
        case UInt8(ascii: ":") where depth == 1: afterColon = true
        case UInt8(ascii: ",") where depth == 1: (end, afterColon, key) = (i, false, nil)
        default: break
        }
    }
    let members = end == 0 ? nil : try? JSONSerialization.jsonObject(with: Data(bytes[..<end]) + Data("}".utf8)) as? [String: Any]
    let cut = key.flatMap { try? JSONSerialization.jsonObject(with: Data(bytes[$0]), options: .fragmentsAllowed) as? String }
    return (members ?? [:], cut)
}

/// The same call in PermissionRequest and PostToolUse (there is no `tool_use_id` in the first): tool + input, key order aside.
/// nil for the two tools that ask the user: the answer is added to their input.
func toolFingerprint(tool: String?, input: Any?) -> String? {
    guard let tool, let input, tool != "AskUserQuestion", tool != "ExitPlanMode", JSONSerialization.isValidJSONObject([input]),
          let json = try? JSONSerialization.data(withJSONObject: [tool, input], options: .sortedKeys) else { return nil }
    return SHA256.hash(data: json).prefix(8).map { String(format: "%02x", $0) }.joined()
}

func validFingerprint(_ s: String?) -> String? {
    guard let s, s.utf8.count == 16, s.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }) else { return nil }
    return s
}
