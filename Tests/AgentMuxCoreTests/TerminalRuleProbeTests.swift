@testable import AgentMuxCore
import Foundation
import Testing

@Suite struct TerminalRuleProbeTests {
    @Test func capturedTextIsSuggestedFromTheCurrentTurn() throws {
        let capture = """
        @@container id running time 10
        @@automationPreview
        ■ unexpected status 503 Service Unavailable
        › A more recent request
        ⓘThis content can’t be shown
          We take extra care with some cybersecurity requests.
        › Ask Codex to do anything
        """
        let preview = try TerminalRuleProbe.parsePreview(capture).get()
        #expect(preview.suggestedText == "ⓘThis content can’t be shown")
        #expect(preview.screen.contains("We take extra care"))
    }

    @Test func oldDiagnosticsBeforeTheLatestSubmissionAreNotSuggested() throws {
        let preview = try TerminalRuleProbe.parsePreview("""
        @@automationPreview
        ■ unexpected status 503 Service Unavailable
        › The latest message
        • The sample job is complete.
        › Ask Codex to do anything
        """).get()
        #expect(preview.suggestedText == "• The sample job is complete.")
    }

    @Test func terminalMatchingIsLiteralAndOnlyEmitsVerdicts() throws {
        let watches = [
            TerminalRuleProbe.Watch(token: 0, pane: "%1", text: "Waiting [12]*"),
            TerminalRuleProbe.Watch(token: 1, pane: "%1", text: "Waiting [1]"),
            TerminalRuleProbe.Watch(token: 2, pane: "%1", text: "it's ready for review"),
            TerminalRuleProbe.Watch(token: 3, pane: "%2", text: "unavailable"),
        ]
        let script = """
        tm() {
          if [ "$4" = "%2" ] || [ "$5" = "%2" ]; then return 1; fi
          printf '%s\\n' 'Waiting [12]*' "it's ready for review" 'other terminal output'
        }
        \(TerminalRuleProbe.matchScript(watches))
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(output == "@@rulematch 0 1\n@@rulematch 1 0\n@@rulematch 2 1\n")
        let snapshot = try InventoryProbe.parse("@@begin 1 tests\n" + output + "@@end tests\n", nonce: "tests")
        #expect(snapshot.terminalRuleMatches == [0: true, 1: false, 2: true])
    }

    @Test func previewRulesMigrateAndLiteralTextCanAuthorizeSend() throws {
        let connection = AgentFault(kind: .error, code: "connection_error", isRetryable: true)
        let service = AgentFault(kind: .error, code: "service_error", isRetryable: true)
        let restricted = AgentFault(kind: .error, code: "content_restricted", isRetryable: false)
        let encoded = Data(#"{"scenario":"connectionError","action":"sendMessage","message":"continue","enabled":true}"#.utf8)
        let old = try JSONDecoder().decode(AgentAutomationRule.self, from: encoded)
        #expect(old.matchText == nil && old.messageToSend(after: connection) == "continue")
        #expect(old.messageToSend(after: service) == nil)

        // The user's literal condition authorizes the configured response;
        // the final send still rechecks that text, agent identity and prompt.
        let rule = AgentAutomationRule(action: .sendMessage, message: "continue", matchText: "Please try again")
        let restored = try JSONDecoder().decode(AgentAutomationRule.self, from: JSONEncoder().encode(rule))
        #expect(restored.isValid && restored.scenario == nil)
        #expect(restored.messageToSend(after: connection) == "continue")
        #expect(restored.messageToSend(after: service) == "continue")
        #expect(restored.messageToSend(after: restricted) == "continue")
        #expect(restored.messageToSend(after: AgentFault(kind: .error, code: "error", isRetryable: false)) == "continue")
        #expect(restored.messageToSend(after: nil) == "continue")
        #expect(!AgentAutomationRule(action: .sendMessage, message: "continue").isValid)
    }
}
