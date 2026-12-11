import Foundation

/// A newly completed turn must be observed in the same conversation and live
/// process. Terminal activity and the presence of a rollout file alone say
/// nothing about completion.
public struct CodexCompletionTracker: Sendable {
    public struct Completion: Sendable, Equatable {
        public let at: Date
        public let turnID: UUID?
    }

    public struct Sample: Sendable, Equatable {
        public let pane: String
        public let process: AgentApproval.Agent
        public let threadID: UUID
        public let observedAt: Date
        public let completion: Completion?
    }

    private struct Cursor: Sendable {
        let process: AgentApproval.Agent
        let threadID: UUID
        let baseline: Date
        let baselineTurnID: UUID?
    }

    private struct Reported: Sendable {
        var through = Date.distantPast
        var turnIDs: Set<UUID> = []

        mutating func insert(_ completion: Completion) -> Bool {
            guard completion.at > through else { return false }
            if let id = completion.turnID, !turnIDs.insert(id).inserted { return false }
            through = completion.at
            return true
        }
    }

    private var server: InventorySnapshot.Server?
    private var containerID: String?
    private var cursors: [String: Cursor] = [:]
    private var reported: [UUID: Reported] = [:]

    public init() {}

    public mutating func update(snapshot: InventorySnapshot, detections: [String: AgentDetection]) -> Set<String> {
        guard let currentServer = snapshot.server else { return [] }
        if server != currentServer || containerID != snapshot.container?.id {
            self = Self()
            server = currentServer
            containerID = snapshot.container?.id
        }

        // A missing log or process-table sample is not a new session. Keep the
        // cursor until the pane goes away or the process can be shown to differ.
        let livePanes = Set(snapshot.panes.lazy.map(\.id).filter(snapshot.hasRealSession))
        cursors = cursors.filter { pane, cursor in
            guard livePanes.contains(pane) else { return false }
            guard let agent = detections[pane], let pid = agent.pid, let start = agent.startTicks else { return true }
            return agent.kind == .codex && cursor.process.pid == pid && cursor.process.startTicks == start
        }

        var finished: Set<String> = []
        for pane in detections.keys.sorted() {
            guard livePanes.contains(pane), let agent = detections[pane], agent.kind == .codex,
                  let pid = agent.pid, let start = agent.startTicks, let sample = snapshot.codexCompletionSamples[pid],
                  sample.pane == pane, sample.process.startTicks == start else { continue }

            guard let previous = cursors[pane], previous.process == sample.process, previous.threadID == sample.threadID else {
                // Startup, a conversation switch, or a restarted process can
                // expose old history. It is a baseline, never an inbox event.
                cursors[pane] = Cursor(process: sample.process, threadID: sample.threadID,
                                       baseline: max(sample.observedAt, sample.completion?.at ?? .distantPast),
                                       baselineTurnID: sample.completion?.turnID)
                continue
            }
            guard let completion = sample.completion, completion.at > previous.baseline else { continue }
            if let turnID = completion.turnID, turnID == previous.baselineTurnID { continue }
            // Two views of one conversation must not post the same turn twice.
            if reported[sample.threadID, default: Reported()].insert(completion) { finished.insert(pane) }
        }

        let watched = Set(cursors.values.map(\.threadID))
        reported = reported.filter { watched.contains($0.key) }
        return finished
    }
}
