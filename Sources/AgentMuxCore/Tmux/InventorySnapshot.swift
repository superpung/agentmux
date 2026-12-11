import Foundation

/// One read of a target: container identity, tmux server, its objects, the
/// process trees under its panes and evidence about agent candidates. Text
/// fields come from the remote side and are untrusted display strings.
public struct InventorySnapshot: Sendable, Equatable {
    public struct Container: Sendable, Equatable {
        public var id: String
        public var status: String
        public var startedAt: String
        public var pid: Int
    }

    public struct Server: Sendable, Equatable {
        public var pid: Int
        public var startTime: Int
        public var socketPath: String
    }

    public struct Session: Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
    }

    public struct Window: Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
    }

    /// One row of `list-panes -a`: a pane as reached through one session and
    /// window. A pane in a linked window has several memberships.
    public struct Membership: Sendable, Equatable {
        public var sessionID: String
        public var windowID: String
        public var paneID: String
        public var windowIndex: Int
        public var paneIndex: Int
        public var paneActive: Bool
        public var windowActive: Bool
    }

    public struct Pane: Sendable, Equatable, Identifiable {
        public var id: String
        public var pid: Int
        public var dead: Bool
        public var width: Int
        public var height: Int
        public var currentCommand: String
        public var currentPath: String
        public var title: String
    }

    /// A process at `depth` below a pane's root process (depth 0 is the root).
    public struct ProcessNode: Sendable, Equatable {
        public var paneID: String
        public var depth: Int
        public var pid: Int
        public var ppid: Int
        /// `ps` STAT, e.g. `S`, `Rl+`, `Z` (zombie).
        public var state: String
        public var command: String

        public var isZombie: Bool { state.hasPrefix("Z") }
    }

    public struct AgentEvidence: Sendable, Equatable {
        public var pid: Int
        /// `/proc/<pid>/exe` target; may end in " (deleted)" after an update.
        public var executable: String
        /// First arguments, newlines replaced by spaces, each truncated.
        public var arguments: [String]
        /// Only CODEX_HOME, CLAUDE_CONFIG_DIR and TMUX_PANE are collected.
        public var environment: [String: String]
        /// Start time in clock ticks since boot, for process identity.
        public var startTicks: Int?
        /// Claude session log's last event as "type/subtype" (structural only,
        /// no content), e.g. "system/turn_duration" or "assistant/". nil when
        /// no log was read.
        public var logEvent: String?
        /// Seconds since the session log was last written.
        public var logAgeSeconds: Int?
        public var antigravityDirectory: String? = nil
        public var antigravityVersion: String? = nil
    }

    /// Token usage read from an agent's session log (structural numbers only).
    public struct AgentUsage: Sendable, Equatable {
        /// Tokens in the current context (the last request's prompt size).
        public var contextTokens: Int?
        /// The model's context window, when the log records it (Codex).
        public var contextWindow: Int?
        /// Rate-limit used percent, when the log records it (Codex weekly).
        public var rateLimitPercent: Double?
        /// Context window used percent, reported directly (Claude status line).
        public var contextPercent: Double?
        /// 5-hour rolling limit used percent (Claude status line; Codex primary).
        public var fiveHourPercent: Double?
        /// 7-day / weekly limit used percent (Claude status line; Codex secondary).
        public var sevenDayPercent: Double?
        /// Unix epoch when the 5-hour window resets, when reported.
        public var fiveHourResetsAt: Int?
        /// Unix epoch when the 7-day/weekly window resets, when reported.
        public var sevenDayResetsAt: Int?

        public init(contextTokens: Int? = nil, contextWindow: Int? = nil, rateLimitPercent: Double? = nil,
                    contextPercent: Double? = nil, fiveHourPercent: Double? = nil, sevenDayPercent: Double? = nil,
                    fiveHourResetsAt: Int? = nil, sevenDayResetsAt: Int? = nil) {
            self.contextTokens = contextTokens
            self.contextWindow = contextWindow
            self.rateLimitPercent = rateLimitPercent
            self.contextPercent = contextPercent
            self.fiveHourPercent = fiveHourPercent
            self.sevenDayPercent = sevenDayPercent
            self.fiveHourResetsAt = fiveHourResetsAt
            self.sevenDayResetsAt = sevenDayResetsAt
        }

        /// Fraction of the context window in use, when both are known.
        public var contextFraction: Double? {
            guard let contextTokens, let contextWindow, contextWindow > 0 else { return nil }
            return Double(contextTokens) / Double(contextWindow)
        }

        /// Context fill as a fraction (0-1): the directly-reported percent when
        /// present (Claude status line), else computed from tokens/window.
        public var contextUsedFraction: Double? {
            if let contextPercent { return contextPercent / 100 }
            return contextFraction
        }

        /// Claude's session log omits the context window; Claude Code uses
        /// 200k, or 1M for extended-context models, and exposes the exact value
        /// only to its status line. We infer it safely: a context over 200k
        /// must be a 1M window, and ≤200k is treated as 200k. This can overstate
        /// the fraction for a 1M model at low usage, but never understates a
        /// near-full context. Codex records its own window, so this is a no-op.
        public func withInferredWindow() -> Self {
            guard contextWindow == nil, let contextTokens else { return self }
            var copy = self
            copy.contextWindow = contextTokens > 200_000 ? 1_000_000 : 200_000
            return copy
        }
    }

    /// Progress of a long-running job in an agent's pane, from the per-pane JSON
    /// the `agentmux-progress` wrapper writes. Structural only (counts, times,
    /// a short status line), never the conversation.
    public struct AgentProgress: Sendable, Equatable, Decodable, Identifiable {
        public var id: String = ""
        public var label: String
        public var state: String
        public var phase: String?
        public var unit: String?
        /// The tmux pane the job runs in, so it maps to the right agent even when
        /// the file is keyed by a custom --id.
        public var pane: String?
        /// Original reporter input, retained when live thread evidence corrects it.
        public var reportedPane: String?
        /// Per-command identity survives a shared Codex app-server's stale pane environment.
        public var codexThreadID: String?
        public var paneIsExplicit: Bool
        public var runID: String?
        public var current: Int?
        public var total: Int?
        public var percent: Double?
        public var message: String?
        public var startedAt: Double?
        public var finishedAt: Double?
        public var firstReportedAt: Double?
        public var updatedAt: Double?
        public var sourceUpdatedAt: Double?
        public var progressAt: Double?
        public var etaSeconds: Int?
        public var etaAt: Double?
        public var exitCode: Int?
        public var details: [Detail]
        public var supersedes: [String]

        public struct Detail: Sendable, Equatable, Decodable, Identifiable {
            public var id: String { key ?? label }
            public var key: String?
            public var label: String
            public var current: Double?
            public var total: Double?
            public var unit: String?

            enum CodingKeys: String, CodingKey { case key = "id", label, current, total, unit }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                label = try c.decode(String.self, forKey: .label)
                key = try? c.decodeIfPresent(String.self, forKey: .key)
                current = try? c.decodeIfPresent(Double.self, forKey: .current)
                total = try? c.decodeIfPresent(Double.self, forKey: .total)
                unit = try? c.decodeIfPresent(String.self, forKey: .unit)
            }

            public var fraction: Double? {
                guard let current, let total, total > 0 else { return nil }
                return max(0, min(1, current / total))
            }

            public var amount: String? {
                guard let current, let total else { return nil }
                func text(_ value: Double) -> String {
                    value.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
                }
                return "\(text(current))/\(text(total))"
            }
        }

        private struct OptionalDetail: Decodable {
            let value: Detail?
            init(from decoder: Decoder) throws { value = try? Detail(from: decoder) }
        }

        enum CodingKeys: String, CodingKey {
            case label, state, pane, current, total, percent, message, phase, unit, details, supersedes
            case codexThreadID = "codex_thread_id"
            case paneIsExplicit = "pane_explicit"
            case requestedPane = "requested_pane"
            case runID = "run_id"
            case startedAt = "started_at"
            case finishedAt = "finished_at"
            case firstReportedAt = "first_reported_at"
            case updatedAt = "updated_at"
            case sourceUpdatedAt = "source_updated_at"
            case progressAt = "progress_at"
            case etaSeconds = "eta_seconds"
            case etaAt = "eta_at"
            case exitCode = "exit_code"
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            label = (try? c.decodeIfPresent(String.self, forKey: .label)) ?? nil ?? "job"
            state = (try? c.decodeIfPresent(String.self, forKey: .state)) ?? nil ?? "running"
            phase = try? c.decodeIfPresent(String.self, forKey: .phase)
            unit = try? c.decodeIfPresent(String.self, forKey: .unit)
            pane = try? c.decodeIfPresent(String.self, forKey: .pane)
            reportedPane = (try? c.decodeIfPresent(String.self, forKey: .requestedPane)) ?? pane
            codexThreadID = try? c.decodeIfPresent(String.self, forKey: .codexThreadID)
            paneIsExplicit = (try? c.decodeIfPresent(Bool.self, forKey: .paneIsExplicit)) ?? false
            runID = try? c.decodeIfPresent(String.self, forKey: .runID)
            current = try? c.decodeIfPresent(Int.self, forKey: .current)
            total = try? c.decodeIfPresent(Int.self, forKey: .total)
            percent = try? c.decodeIfPresent(Double.self, forKey: .percent)
            message = try? c.decodeIfPresent(String.self, forKey: .message)
            startedAt = try? c.decodeIfPresent(Double.self, forKey: .startedAt)
            finishedAt = try? c.decodeIfPresent(Double.self, forKey: .finishedAt)
            firstReportedAt = try? c.decodeIfPresent(Double.self, forKey: .firstReportedAt)
            updatedAt = try? c.decodeIfPresent(Double.self, forKey: .updatedAt)
            sourceUpdatedAt = try? c.decodeIfPresent(Double.self, forKey: .sourceUpdatedAt)
            progressAt = try? c.decodeIfPresent(Double.self, forKey: .progressAt)
            etaSeconds = try? c.decodeIfPresent(Int.self, forKey: .etaSeconds)
            etaAt = try? c.decodeIfPresent(Double.self, forKey: .etaAt)
            exitCode = try? c.decodeIfPresent(Int.self, forKey: .exitCode)
            details = ((try? c.decodeIfPresent([OptionalDetail].self, forKey: .details)) ?? []).compactMap(\.value)
            supersedes = (try? c.decodeIfPresent([String].self, forKey: .supersedes)) ?? []
        }

        /// Counts take precedence over percentages left by older reporters.
        public var fraction: Double? {
            if let current, let total, total > 0 {
                return max(0, min(1, Double(current) / Double(total)))
            }
            guard let percent, percent.isFinite else { return nil }
            return max(0, min(1, percent / 100))
        }

        public var isActive: Bool { !["done", "failed", "cancelled", "stopped"].contains(state) }

        public func isStale(at now: Double) -> Bool {
            isActive && updatedAt.map { now - $0 > 90 } == true
        }

        public func elapsed(at now: Double) -> Int? {
            guard let startedAt else { return nil }
            let end = isActive ? now : (finishedAt ?? updatedAt ?? startedAt)
            return max(0, Int(end - startedAt))
        }

        public func remaining(at now: Double) -> Int? {
            guard let finish = estimatedFinish(at: now) else { return nil }
            return Int(ceil(finish - now))
        }

        public func estimatedFinish(at now: Double) -> Double? {
            guard state == "running", !isStale(at: now), let etaSeconds, etaSeconds > 0,
                  let sampledAt = etaAt ?? updatedAt, sampledAt <= now,
                  now - sampledAt <= 90 else { return nil }
            let finish = sampledAt + Double(etaSeconds)
            return finish > now ? finish : nil
        }

        public static func displayOrder(_ jobs: [Self]) -> [Self] {
            let replaced = Set(jobs.flatMap(\.supersedes))
            return jobs.filter { !replaced.contains($0.id) }.sorted {
                if $0.isActive != $1.isActive { return $0.isActive }
                if !$0.isActive {
                    let a = $0.finishedAt ?? $0.updatedAt ?? 0
                    let b = $1.finishedAt ?? $1.updatedAt ?? 0
                    if a != b { return a > b }
                }
                let a = $0.startedAt ?? $0.firstReportedAt ?? 0
                let b = $1.startedAt ?? $1.firstReportedAt ?? 0
                return a == b ? $0.id < $1.id : a < b
            }
        }
    }

    public var container: Container?
    public var uid: Int?
    /// `ID` from /etc/os-release, e.g. `ubuntu`.
    public var osID: String?
    public var tmuxVersion: String?
    public var server: Server?
    public var sessions: [Session] = []
    public var windows: [Window] = []
    public var memberships: [Membership] = []
    public var panes: [Pane] = []
    public var processes: [ProcessNode] = []
    public var agents: [Int: AgentEvidence] = [:]
    /// Server-computed screen activity verdict per agent pane ("working" /
    /// "idle" / "unknown"). The screen content never leaves the container.
    public var screenStates: [String: String] = [:]
    public enum ScreenSignal: String, Sendable {
        case elapsed, interrupt, selection, ready, prompt, noSignal, captureFailed, skippedForLog
    }
    /// The rule that produced the verdict, or why the screen was not read.
    public var screenSignals: [String: ScreenSignal] = [:]
    /// Server-computed session-log verdict per Codex pane ("working" / "idle"),
    /// from the rollout's last task_started/task_complete/turn_aborted.
    public var logStates: [String: String] = [:]
    public struct CodexTurn: Sendable, Equatable {
        public enum Event: String, Sendable {
            case started = "task_started"
            case completed = "task_complete"
            case aborted = "turn_aborted"
        }
        public let event: Event
        public let timestamp: String?
    }
    /// Last Codex turn boundary in the probed log tail, for diagnostics.
    public var codexTurns: [String: CodexTurn] = [:]
    /// A structurally identified conversation and its latest successful turn,
    /// keyed by the TUI's PID so another Codex in the pane cannot claim it.
    public var codexCompletionSamples: [Int: CodexCompletionTracker.Sample] = [:]
    /// Pane id → the state the agent itself reports (Claude's per-process
    /// session record): "busy", "idle", "waiting-input" or "waiting-approval".
    public var agentStates: [String: String] = [:]
    /// Verified live approval dialogs; only process identity and a digest leave the target.
    public var approvals: [String: AgentApproval.Request] = [:]
    public var terminalRuleMatches: [Int: Bool] = [:]
    /// Panes whose agent is waiting out an API retry (shown on its screen).
    public var retrying: Set<String> = []
    /// Pane id → why its agent's last turn stopped short (usage limit or an
    /// error), when it did.
    public var faults: [String: AgentFault] = [:]
    /// Token usage per agent pane, read from the session log (numbers only).
    public var usage: [String: AgentUsage] = [:]
    /// Long-job progress per agent pane, from the agentmux-progress wrapper.
    public var progress: [String: AgentProgress] = [:]
    /// Exact thread identity from a TUI's `codex resume <uuid>`, never its conversation.
    public var codexThreads: [String: Set<String>] = [:]
    /// Model id per agent pane (e.g. "claude-opus-5-5", "gpt-6-astra"), read
    /// from the session log (metadata only).
    public var models: [String: String] = [:]
    /// A verified title from the current conversation, if reported by the provider.
    public var conversationTitles: [String: String] = [:]
    /// Reasoning effort per agent pane ("medium"/"high"/"xhigh"), when known.
    public var efforts: [String: String] = [:]
    /// Non-secret account identity per agent pane ("claude:<uuid>" /
    /// "codex:<id>"), when a readable account id exists — used only to merge the
    /// same login across config dirs/containers in the dashboard. Never a token.
    public var accounts: [String: String] = [:]
    /// Seconds since each agent pane's session log was last written — a proxy
    /// for when the agent was last active.
    public var lastActiveSeconds: [String: Int] = [:]
    public var processTableAvailable = true
    /// Set when the target was reached but tmux was not usable.
    public var failure: RemoteFailure?

    public init() {}

    /// A legacy wrapper can exit before the next poll. Keep the exact thread
    /// identity already verified for that run so its completion stays visible.
    public mutating func retainProgressIdentity(from previous: Self?) {
        guard let previous, let server, previous.server == server else { return }
        for key in progress.keys {
            guard var job = progress[key], job.codexThreadID == nil,
                  let run = job.runID, !run.isEmpty,
                  let old = previous.progress[key], old.runID == run else { continue }
            job.codexThreadID = old.codexThreadID
            progress[key] = job
        }
        resolveProgressOwners()
    }

    mutating func resolveProgressOwners() {
        for key in progress.keys {
            guard var job = progress[key],
                  let rawID = job.codexThreadID, let thread = UUID(uuidString: rawID)?.uuidString.lowercased()
            else { continue }
            if let owners = codexThreads[thread], owners.count == 1 {
                // An explicit pane can still be copied from a shared daemon's
                // stale environment. Exact live thread identity wins over it.
                job.pane = owners.first
            } else if !job.paneIsExplicit, codexThreads[thread] != nil {
                // Two views of the same thread are ambiguous; do not choose one.
                job.pane = nil
            } else if !job.paneIsExplicit, let pane = job.pane,
                      codexThreads.contains(where: { $0.key != thread && $0.value.contains(pane) }) {
                // A daemon's inherited pane belongs to a different known thread.
                job.pane = nil
            }
            progress[key] = job
        }
    }

    public func pane(_ id: String) -> Pane? {
        panes.first { $0.id == id }
    }

    /// A pane's membership in a real session, preferring one that isn't an
    /// AgentMux grouped mirror session ("agentmux-…"). Grouped sessions share a
    /// real session's windows, so a pane can be a member of both; labels and
    /// identity must come from the real one, and must not flip when a mirror
    /// opens or closes.
    public func primaryMembership(of paneID: String) -> Membership? {
        let rows = memberships.filter { $0.paneID == paneID }
        func isGrouped(_ sessionID: String) -> Bool {
            (sessions.first { $0.id == sessionID }?.name ?? "").hasPrefix(RemoteCommand.groupedSessionPrefix)
        }
        return rows.first { !isGrouped($0.sessionID) } ?? rows.first
    }

    /// Whether a pane belongs to any real (non-grouped) session. A pane that
    /// lives only in an AgentMux grouped mirror session is a ghost — its real
    /// session was killed and only our mirror is keeping the window alive.
    public func hasRealSession(_ paneID: String) -> Bool {
        memberships.contains { membership in
            guard membership.paneID == paneID else { return false }
            let name = sessions.first { $0.id == membership.sessionID }?.name ?? ""
            return !name.hasPrefix(RemoteCommand.groupedSessionPrefix)
        }
    }
}
