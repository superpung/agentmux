import Foundation

/// WindowGroup reuses equal values. Explicit opens get a new identity even
/// when another window is browsing the same directory.
package struct FilesWindowSpec: Codable, Hashable, Sendable {
    package let targetID: String
    package let root: String
    // Older saved windows only encoded targetID and root.
    private let id: UUID?

    package init(targetID: String, root: String) {
        self.targetID = targetID
        self.root = root
        id = UUID()
    }
}

/// Links reuse the most recently focused window for their target and root.
package struct FilesWindowRegistry {
    private var windows: [FilesWindowSpec] = []

    package init() {}

    package mutating func register(_ spec: FilesWindowSpec, isKey: Bool) {
        if isKey {
            close(spec)
            windows.append(spec)
        } else if !windows.contains(spec) {
            // Restoring a window in the background must not steal focus.
            windows.insert(spec, at: 0)
        }
    }

    package mutating func close(_ spec: FilesWindowSpec) {
        windows.removeAll { $0 == spec }
    }

    package func destination(targetID: String, root: String) -> FilesWindowSpec {
        windows.last { $0.targetID == targetID && $0.root == root }
            ?? FilesWindowSpec(targetID: targetID, root: root)
    }
}
