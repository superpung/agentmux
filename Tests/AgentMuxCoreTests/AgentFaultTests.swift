@testable import AgentMuxCore
import Foundation
import Testing

/// A turn that stopped on a usage limit or an error, as the probe reports it
/// (fields captured from real Claude transcripts and Codex screens, 2026-10),
/// and the tracker that reports each occurrence once.
@Suite struct AgentFaultTests {
    private func fault(_ line: String) -> AgentFault? {
        AgentFault.parse(line.split(separator: " "))
    }

    @Test func claudeQuotaRejectionIsAUsageLimit() throws {
        let f = try #require(fault("claude rate_limit rejected 1791700800 five_hour 1791690000"))
        #expect(f.kind == .usageLimit)
        #expect(f.resetsAt == 1_791_700_800)
        #expect(f.summary == "5-hour limit")
        #expect(!f.isRetryable)
    }

    @Test func onlyClassifiedConnectionAndServerErrorsAreRetryable() throws {
        // "API Error: EPROTO: The TLS handshake failed" / "Connection lost mid-response".
        let tls = try #require(fault("claude connection_error - - - 1791690000"))
        #expect(tls.kind == .error && tls.isRetryable && tls.summary == "Connection error")
        #expect(tls.occurredAt == 1_791_690_000)
        #expect(tls.scenario == .connectionError)
        let lost = try #require(fault("claude service_error - - - -"))
        #expect(lost.kind == .error && lost.isRetryable && lost.scenario == .serviceError)
        #expect(fault("claude unknown - - - -")?.isRetryable == false)
        #expect(fault("claude api_error - - - -")?.isRetryable == false)
        #expect(fault("claude rate_limit - - - -")?.isRetryable == false)
    }

    @Test func claudeAuthAndBadRequestsAreNotRetried() {
        #expect(fault("claude authentication_failed - - - -")?.isRetryable == false)
        #expect(fault("claude invalid_request - - - -")?.isRetryable == false)
        #expect(fault("claude billing_error - - - -")?.isRetryable == false)
    }

    @Test func codexClasses() {
        #expect(fault("codex usage_limit - - - -")?.kind == .usageLimit)
        #expect(fault("codex error - - - -")?.isRetryable == false)
        #expect(fault("codex connection_error - - - -")?.isRetryable == true)
        #expect(fault("codex fatal - - - -")?.isRetryable == false)
        #expect(fault("codex content_restricted - - - -")?.scenario == .contentRestricted)
        #expect(fault("codex content_restricted - - - -")?.isRetryable == false)
        #expect(fault("other error") == nil)
        #expect(fault("claude") == nil)
    }

    @Test func aNewStopReasonInvalidatesThePendingOccurrence() throws {
        let connection = try #require(fault("codex connection_error - - - -"))
        let restriction = try #require(fault("codex content_restricted - - - -"))
        #expect(!connection.isSameOccurrence(as: restriction))
        var tracker = FaultTracker()
        let now = Date()
        _ = tracker.update(["%6": connection], now: now)
        tracker.abandon("%6")
        #expect(tracker.update(["%6": restriction], now: now + 1)["%6"] == restriction)
    }

    @Test func legacyAutomationRulesRemainLimitedToOperationalStops() throws {
        let connection = try #require(fault("codex connection_error - - - -"))
        let service = try #require(fault("codex service_error - - - -"))
        let restriction = try #require(fault("codex content_restricted - - - -"))
        for scenario in AgentFault.Scenario.allCases {
            let rule = AgentAutomationRule(scenario: scenario, action: .sendMessage, message: "continue")
            let persisted = try JSONEncoder().encode(rule)
            let restored = try JSONDecoder().decode(AgentAutomationRule.self, from: persisted)
            #expect(restored.isValid == scenario.allowsMessage)
            let operationalFault = scenario == .serviceError ? service : connection
            #expect(restored.messageToSend(after: operationalFault) == (restored.isValid ? "continue" : nil))
            #expect(restored.messageToSend(after: restriction) == nil)
        }
        let paused = AgentAutomationRule(scenario: .connectionError, action: .sendMessage,
                                         message: "continue after the connection recovers", enabled: false)
        #expect(paused.isValid && paused.messageToSend(after: connection) == nil)
        let notify = AgentAutomationRule(scenario: .contentRestricted, action: .notify)
        #expect(notify.isValid && notify.messageToSend(after: restriction) == nil)
    }

    @Test func probeLineParses() throws {
        let out = """
        @@begin 1 n0nce
        @@uid 0
        @@tmux tmux 3.4
        @@server 1 2 /tmp/tmux-0/default
        @@section agents
        @@fault %14 claude unknown - - - 1791690000 1791689990
        @@fault %6 codex error - - - - -
        @@fault bad codex error - - - -
        @@end n0nce
        """
        let s = try InventoryProbe.parse(out, nonce: "n0nce")
        #expect(s.faults["%14"]?.code == "unknown")
        #expect(s.faults["%6"]?.kind == .error)
        #expect(s.faults.count == 2)
    }

    @Test func onlyVerifiedClaudeCutoffCanOverrideBusy() throws {
        let agent = AgentDetection(paneID: "%287", kind: .claudeCode, pid: 60, confidence: .high,
                                   evidence: [], children: [])
        let input = """
        @@begin 1 probe
        @@agentstate %287 busy
        @@fault %287 claude service_error - - - 1797256818 - background
        @@end probe
        """
        var snapshot = try InventoryProbe.parse(input, nonce: "probe")
        func activity() -> AgentActivity {
            ActivityDetector.observe(pane: "%287", agent: agent, in: snapshot).activity
        }
        #expect(activity() == .idle)
        #expect(snapshot.faults["%287"]?.isRetryable == true)
        snapshot.agentStates["%287"] = "waiting-approval"
        #expect(activity() == .waitingApproval)
        snapshot.agentStates["%287"] = "busy"
        snapshot.retrying.insert("%287")
        #expect(activity() == .working)
        snapshot.retrying.remove("%287")
        snapshot.faults["%287"] = fault("claude service_error - - - 1797256818 -")
        #expect(activity() == .working)
        snapshot.faults["%287"] = fault("claude service_error - - - - - background")
        #expect(activity() == .working)
    }

    @Test func lastToolCallTimeParses() {
        #expect(fault("claude unknown - - - 1793270956 1793270927")?.progressAt == 1_793_270_927)
        #expect(fault("claude unknown - - - 1793270956 -")?.progressAt == nil)
        #expect(fault("claude unknown - - - 1793270956")?.progressAt == nil)
        #expect(fault("codex error - - - - 1793270100")?.progressAt == 1_793_270_100)
    }

    @Test func trackerReportsEachOccurrenceOnce() throws {
        var tracker = FaultTracker()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let first = try #require(fault("claude unknown - - - 100"))
        // A target's first poll only records what is already there.
        #expect(tracker.update(["%1": first], now: t0, report: false).isEmpty)
        #expect(tracker.update(["%1": first], now: t0 + 5).isEmpty)
        // A new error record is a new occurrence.
        let second = try #require(fault("claude unknown - - - 200"))
        #expect(tracker.update(["%1": second], now: t0 + 10)["%1"] == second)
        // Cleared, then back: reported again.
        #expect(tracker.update([:], now: t0 + 15).isEmpty)
        #expect(tracker.update(["%1": second], now: t0 + 20).count == 1)
    }

    @Test func trackerTreatsAFaultSurvivingANudgeAsNew() throws {
        var tracker = FaultTracker()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let codex = try #require(fault("codex error - - - -"))
        #expect(tracker.update(["%6": codex], now: t0).count == 1)
        #expect(!tracker.isHandled("%6"))
        tracker.noteNudge("%6", at: t0 + 1)
        #expect(tracker.update(["%6": codex], now: t0 + 60).isEmpty)
        #expect(tracker.isHandled("%6"))
        #expect(tracker.update(["%6": codex], now: t0 + 1 + FaultTracker.renudgeAfter).count == 1)
        #expect(tracker.update(["%6": codex], now: t0 + 200).isEmpty)
    }

    @Test func abandonedFaultStaysHandledUntilItClears() throws {
        var tracker = FaultTracker()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let codex = try #require(fault("codex error - - - -"))
        _ = tracker.update(["%6": codex], now: t0)
        tracker.noteNudge("%6", at: t0 + 1)
        tracker.abandon("%6")
        #expect(tracker.update(["%6": codex], now: t0 + 1000).isEmpty)
        #expect(tracker.isHandled("%6"))
        _ = tracker.update([:], now: t0 + 1010)
        #expect(tracker.update(["%6": codex], now: t0 + 1020).count == 1)
        #expect(!tracker.isHandled("%6"))
    }
}
