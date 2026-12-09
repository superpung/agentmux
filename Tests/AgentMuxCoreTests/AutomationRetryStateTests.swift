import AgentMuxCore
import Foundation
import Testing

@Suite struct AutomationRetryStateTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    @Test func aQuickRepeatPausesOnlyTheRuleThatSent() throws {
        var state = AutomationRetryState()
        let reservation = state.reserve(ruleID: "retry", at: start)
        let send = try #require(reservation)
        state.finish(send, mayHaveSubmitted: true, at: start + 1)

        #expect(state.pauseIfRepeated("different-rule", enabled: true, at: start + 5) == false)
        #expect(state.pauseIfRepeated("retry", enabled: false, at: start + 5) == false)
        #expect(state.pauseIfRepeated("retry", enabled: true, at: start + 61) == false)
        #expect(state.pauseIfRepeated("retry", enabled: true, at: start + 5) == true)
        #expect(state.pauseIfRepeated("retry", enabled: true, at: start + 6) == false)
        #expect(state.isPaused("retry"))
        #expect(!state.isPaused("different-rule"))
    }

    @Test func pauseAndBudgetSurviveReloadAndResumeKeepsTheBudget() throws {
        var state = AutomationRetryState()
        #expect(state.reserve(ruleID: "retry", at: start) != nil)
        #expect(state.pauseIfRepeated("retry", enabled: true, at: start + 5) == true)

        let saved = try JSONEncoder().encode(state)
        var restored = try JSONDecoder().decode(AutomationRetryState.self, from: saved)
        #expect(restored.isPaused("retry"))
        restored.resume("retry")
        #expect(!restored.isPaused("retry"))
        #expect(restored.pauseIfRepeated("retry", enabled: true, at: start + 10) == false)
        #expect(restored.nextSendNumber(at: start + 10) == 2)
        #expect(restored.reserve(ruleID: "retry", at: start + 11) != nil)
        #expect(restored.pauseIfRepeated("retry", enabled: true, at: start + 12) == true)
    }

    @Test func fixedLimitIsSharedEvenWhenProtectionIsOff() throws {
        var state = AutomationRetryState()
        let reservation = state.reserve(ruleID: "retry", at: start)
        let first = try #require(reservation)
        #expect(first.number == 1)
        state.finish(first, mayHaveSubmitted: true, at: start + 1)
        #expect(state.pauseIfRepeated("retry", enabled: false, at: start + 15) == false)
        #expect(state.reserve(ruleID: "retry", at: start + 15)?.number == 2)
        #expect(state.reserve(ruleID: "default", at: start + 75)?.number == 3)
        #expect(state.reserve(ruleID: "other", at: start + 899) == nil)
        #expect(state.reserve(ruleID: "other", at: start + 901)?.number == 3)
    }

    @Test func confirmedSkipRefundsTheSlotButUncertainSubmissionUsesIt() throws {
        var state = AutomationRetryState()
        let first = state.reserve(ruleID: "retry", at: start)
        let skipped = try #require(first)
        state.finish(skipped, mayHaveSubmitted: false, at: start + 1)
        #expect(state.pauseIfRepeated("retry", enabled: true, at: start + 2) == false)
        let second = state.reserve(ruleID: "retry", at: start + 2)
        let uncertain = try #require(second)
        #expect(uncertain.number == 1)
        state.finish(uncertain, mayHaveSubmitted: true, at: start + 20)
        #expect(state.nextSendNumber(at: start + 22) == 2)
        #expect(state.pauseIfRepeated("retry", enabled: true, at: start + 65) == true)
    }

    @Test func olderRulesDefaultToProtectionAndOptOutRoundTrips() throws {
        let saved = #"{"action":"sendMessage","message":"continue","enabled":true,"matchText":"Service unavailable"}"#
        let rule = try JSONDecoder().decode(AgentAutomationRule.self, from: Data(saved.utf8))
        #expect(rule.pauseOnRapidRepeat)
        let optedOut = AgentAutomationRule(action: .sendMessage, message: rule.message,
                                          matchText: rule.matchText, pauseOnRapidRepeat: false)
        let restored = try JSONDecoder().decode(AgentAutomationRule.self, from: JSONEncoder().encode(optedOut))
        #expect(!restored.pauseOnRapidRepeat)
    }

    @Test func identicalCodexErrorsOnSuccessiveTurnsAreDifferentStops() throws {
        var faults = FaultTracker()
        let old = try #require(AgentFault.parse("codex service_error - - - 100".split(separator: " ")))
        let repeated = try #require(AgentFault.parse("codex service_error - - - 105".split(separator: " ")))
        _ = faults.update(["%1": old], now: start)
        faults.noteNudge("%1", at: start + 1)
        #expect(faults.update(["%1": old], now: start + 2).isEmpty)
        #expect(faults.update(["%1": repeated], now: start + 5)["%1"] == repeated)
    }
}
