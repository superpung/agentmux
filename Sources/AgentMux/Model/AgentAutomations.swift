import AgentMuxCore
import Foundation
import Observation

/// Together with PaneRef, identifies an agent which may receive input.
/// Keep the encoded fields compatible with the saved Auto approval toggles.
struct LiveAgentIdentity: Codable, Equatable, Sendable {
    let destination: String
    let containerID: String?
    let containerStartedAt: String?
    let socketPath: String
    let kind: String
    let agent: AgentApproval.Agent
}

extension TargetState {
    func liveAgent(for ref: PaneRef) -> LiveAgentIdentity? {
        guard lastFailure == nil, snapshotDestination == host.sshDestination,
              let snapshot, snapshot.failure == nil, snapshot.processTableAvailable,
              let server = snapshot.server, snapshot.hasRealSession(ref.paneID),
              target.kind != .docker || snapshot.container != nil,
              target.access.allowsAttach, self.ref(for: ref.paneID) == ref,
              let d = detections[ref.paneID], d.kind.supportsApproval,
              let pid = d.pid, pid > 0, let ticks = d.startTicks, ticks > 0 else { return nil }
        return LiveAgentIdentity(destination: host.sshDestination, containerID: snapshot.container?.id,
                                 containerStartedAt: snapshot.container?.startedAt, socketPath: server.socketPath,
                                 kind: d.kind.rawValue, agent: .init(pid: pid, startTicks: ticks))
    }
}

@MainActor @Observable
final class AgentAutomations {
    private struct Entry: Codable, Equatable {
        let agent: LiveAgentIdentity
        var rules: [AgentAutomationRule]
    }

    private struct RetryEntry: Codable, Equatable {
        let agent: LiveAgentIdentity
        var state: AutomationRetryState
    }

    nonisolated static let defaultRuleID = "default"
    static let defaultPausePreference = "autoContinuePauseOnRapidRepeat"
    static let rapidRepeatDetail = "The condition returned within a minute of an automatic send."

    private static let preferencesKey = "agentAutomationRules"
    private static let retryPreferencesKey = "agentAutomationRetries"
    private var entries: [PaneRef: Entry] = {
        guard let data = UserDefaults.standard.data(forKey: preferencesKey) else { return [:] }
        return (try? JSONDecoder().decode([PaneRef: Entry].self, from: data)) ?? [:]
    }() {
        didSet {
            guard entries != oldValue, let data = try? JSONEncoder().encode(entries) else { return }
            UserDefaults.standard.set(data, forKey: Self.preferencesKey)
        }
    }
    private var retries: [PaneRef: RetryEntry] = {
        guard let data = UserDefaults.standard.data(forKey: retryPreferencesKey) else { return [:] }
        return (try? JSONDecoder().decode([PaneRef: RetryEntry].self, from: data)) ?? [:]
    }() {
        didSet {
            guard retries != oldValue, let data = try? JSONEncoder().encode(retries) else { return }
            UserDefaults.standard.set(data, forKey: Self.retryPreferencesKey)
        }
    }

    func rules(for ref: PaneRef, agent: LiveAgentIdentity) -> [AgentAutomationRule] {
        guard let entry = entries[ref], entry.agent == agent else { return [] }
        return entry.rules
    }

    func store(_ rule: AgentAutomationRule, replacing previousID: String?, for ref: PaneRef, agent: LiveAgentIdentity) {
        guard rule.isValid else { return }
        var rules = rules(for: ref, agent: agent)
        rules.removeAll { $0.id == rule.id || $0.id == previousID }
        rules.append(rule)
        entries[ref] = Entry(agent: agent, rules: rules)
        if let previousID, previousID != rule.id || rule.action != .sendMessage || !rule.pauseOnRapidRepeat {
            resume(previousID, for: ref, agent: agent)
        }
    }

    func remove(_ id: String, for ref: PaneRef, agent: LiveAgentIdentity) {
        let remaining = rules(for: ref, agent: agent).filter { $0.id != id }
        entries[ref] = remaining.isEmpty ? nil : Entry(agent: agent, rules: remaining)
        resume(id, for: ref, agent: agent)
    }

    func retryState(for ref: PaneRef, agent: LiveAgentIdentity) -> AutomationRetryState {
        guard let entry = retries[ref], entry.agent == agent else { return AutomationRetryState() }
        return entry.state
    }

    func storeRetryState(_ state: AutomationRetryState, for ref: PaneRef, agent: LiveAgentIdentity) {
        retries[ref] = state == AutomationRetryState() ? nil : RetryEntry(agent: agent, state: state)
    }

    func resume(_ ruleID: String, for ref: PaneRef, agent: LiveAgentIdentity) {
        var state = retryState(for: ref, agent: agent)
        guard state.isPaused(ruleID) else { return }
        state.resume(ruleID)
        storeRetryState(state, for: ref, agent: agent)
    }
}
