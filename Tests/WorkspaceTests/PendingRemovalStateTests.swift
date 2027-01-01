import Foundation
import Testing
@testable import Workspace

@Suite struct PendingRemovalStateTests {
    /// One string in the file; a kind of a newer version, or a finished text of an earlier build, goes through unchanged.
    @Test func keptReasonIsAKind() throws {
        for (why, raw) in [(KeptReason.declined, "declined"), (.halfMade, "halfMade"), (.restoreFailed, "restoreFailed"),
                           (.changedFile("a:b.txt"), "changedFile:a:b.txt"), (.unknown("later"), "later")] {
            let data = try JSONEncoder().encode([why])
            #expect(String(decoding: data, as: UTF8.self) == "[\"\(raw)\"]")
            #expect(try JSONDecoder().decode([KeptReason].self, from: data) == [why])
        }
    }
}
