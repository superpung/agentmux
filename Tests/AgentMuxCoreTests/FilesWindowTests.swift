import AgentMuxCore
import Foundation
import Testing

struct FilesWindowTests {
    @Test func explicitOpensAreIndependentAndRestorable() throws {
        let first = FilesWindowSpec(targetID: "lab/a", root: "/work")
        let second = FilesWindowSpec(targetID: "lab/a", root: "/work")
        #expect(Set([first, second]).count == 2)
        let saved = try JSONEncoder().encode(first)
        #expect(try JSONDecoder().decode(FilesWindowSpec.self, from: saved) == first)
        let legacy = Data(#"{"targetID":"lab/a","root":"/work"}"#.utf8)
        let restored = try JSONDecoder().decode(FilesWindowSpec.self, from: legacy)
        #expect(restored.targetID == first.targetID && restored.root == first.root)
        #expect(restored != first)
    }

    @Test func previewsFollowFocusWithinTheSameTargetAndRoot() {
        var windows = FilesWindowRegistry()
        let first = FilesWindowSpec(targetID: "lab/a", root: "/work")
        let second = FilesWindowSpec(targetID: "lab/a", root: "/work")
        let otherTarget = FilesWindowSpec(targetID: "lab/b", root: "/work")
        let otherRoot = FilesWindowSpec(targetID: "lab/a", root: "/work/src")
        windows.register(first, isKey: true)
        windows.register(second, isKey: true)
        windows.register(first, isKey: false)
        #expect(windows.destination(targetID: "lab/a", root: "/work") == second)
        windows.register(first, isKey: true)
        windows.register(otherTarget, isKey: true)
        windows.register(otherRoot, isKey: true)
        #expect(windows.destination(targetID: "lab/a", root: "/work") == first)
        #expect(windows.destination(targetID: "lab/b", root: "/work") == otherTarget)
        #expect(windows.destination(targetID: "lab/a", root: "/work/src") == otherRoot)
        windows.close(first)
        #expect(windows.destination(targetID: "lab/a", root: "/work") == second)
        windows.close(second)
        let fallback = windows.destination(targetID: "lab/a", root: "/work")
        #expect(fallback != first && fallback != second)
        #expect(fallback.targetID == "lab/a" && fallback.root == "/work")
    }
}
