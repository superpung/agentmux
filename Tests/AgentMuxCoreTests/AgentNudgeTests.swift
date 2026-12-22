@testable import AgentMuxCore
import Foundation
import Testing

/// The auto-continue keystrokes, run under a real shell against a private
/// local tmux server (its own socket, killed afterwards): the message lands
/// in a running program as typed text plus Enter, and never in a shell.
@Suite(.serialized) struct AgentNudgeTests {
    static let tmuxPath = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test func rejectsBadInput() {
        let argv = ["tmux"]
        #expect(AgentNudge.script("continue", paneID: "%1", quietSeconds: 30, tmux: argv) != nil)
        #expect(AgentNudge.script("  ", paneID: "%1", quietSeconds: 30, tmux: argv) == nil)
        #expect(AgentNudge.script("a\nb", paneID: "%1", quietSeconds: 30, tmux: argv) == nil)
        #expect(AgentNudge.script("/model", paneID: "%1", quietSeconds: 30, tmux: argv) == nil)
        #expect(AgentNudge.script("a\u{001B}b", paneID: "%1", quietSeconds: 30, tmux: argv) == nil)
        #expect(AgentNudge.script("continue", paneID: "1; rm -rf /", quietSeconds: 30, tmux: argv) == nil)
        #expect(AgentNudge.script(String(repeating: "x", count: 501), paneID: "%1", quietSeconds: 30, tmux: argv) == nil)
    }

    @Test func parsesOutcomes() {
        #expect((try? AgentNudge.parse("noise\nSENT\n").get()) == .sent)
        #expect((try? AgentNudge.parse("BUSY").get()) == .busy)
        #expect((try? AgentNudge.parse("GONE").get()) == .gone)
        #expect((try? AgentNudge.parse("DRAFT").get()) == .draft)
        #expect((try? AgentNudge.parse("CHANGED").get()) == .changed)
        guard case let .failure(failure) = AgentNudge.parse("ERR: could not type the message") else {
            Issue.record("expected failure"); return
        }
        #expect(failure.detail == "could not type the message")
    }

    @Test func expectedStopRequiresARecognizedTransientFault() {
        for scenario in AgentFault.Scenario.allCases {
            let expected = AgentNudge.ExpectedStop(agent: .init(pid: 60, startTicks: 10),
                                                   kind: .codex, serverPID: 50, serverStart: 9,
                                                   containerID: nil, scenario: scenario)
            let script = AgentNudge.script("continue", paneID: "%1", quietSeconds: 30, tmux: ["tmux"], expected: expected)
            #expect((script != nil) == (scenario == .connectionError || scenario == .serviceError))
        }
        let literal = AgentNudge.ExpectedStop(agent: .init(pid: 60, startTicks: 10), kind: .codex,
                                              serverPID: 50, serverStart: 9, containerID: nil,
                                              scenario: .contentRestricted, matchText: "This content can’t be shown")
        #expect(AgentNudge.script("continue", paneID: "%1", quietSeconds: 30,
                                  tmux: ["tmux"], expected: literal) != nil)
    }

    @Test func guardedSendRechecksTheFaultAndAgentBeforeSubmitting() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("guarded-nudge-\(UUID().uuidString)")
        let proc = dir.appendingPathComponent("proc")
        let process = proc.appendingPathComponent("60")
        try FileManager.default.createDirectory(at: process, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var fields = Array(repeating: "0", count: 20)
        fields[0] = "S"
        fields[2] = "60"
        fields[5] = "60"
        fields[19] = "10"
        try "60 (codex) \(fields.joined(separator: " "))\n".write(
            to: process.appendingPathComponent("stat"), atomically: true, encoding: .utf8)
        try Data("TMUX_PANE=%1\0".utf8).write(to: process.appendingPathComponent("environ"))
        let connection = "■ Stream disconnected before completion: connection reset by peer\n›\n"
        let restricted = "ⓘThis content can’t be shown\n›\n"

        func run(screen: String, attributes: String? = nil, afterTyping: String? = nil, ticks: Int = 10,
                 scenario: AgentFault.Scenario = .connectionError,
                 matchText: String? = nil, backgroundWait: Bool = false) throws -> (AgentNudge.Outcome, String) {
            let provider = backgroundWait ? "claude" : "codex"
            try "\(provider)\n".write(to: process.appendingPathComponent("comm"), atomically: true, encoding: .utf8)
            let initial = ShellQuote.word(screen)
            let final = ShellQuote.word(afterTyping ?? screen)
            let received = dir.appendingPathComponent(UUID().uuidString)
            let output = ShellQuote.word(received.path)
            let fakeTmux = """
            case "$1" in
              display-message)
                case "$*" in *'#{pane_current_command}'*)
                  case "$*" in *'#{start_time}'*) echo '50 9 0 \(provider)' ;; *) echo \(provider) ;; esac ;;
                *) echo @1 ;;
                esac ;;
              list-clients) ;;
              capture-pane)
                if [ "$2" = "-e" ]; then printf '%s' \(ShellQuote.word(attributes ?? screen)); exit 0; fi
                if [ -e \(output) ]; then printf '%s' \(final); else printf '%s' \(initial); fi ;;
              send-keys) printf '%s\\n' "$*" >> \(output) ;;
            esac
            """
            let expected = AgentNudge.ExpectedStop(agent: .init(pid: 60, startTicks: ticks),
                                                   kind: backgroundWait ? .claudeCode : .codex,
                                                   serverPID: 50, serverStart: 9, containerID: nil,
                                                   scenario: scenario, matchText: matchText,
                                                   waitingForBackgroundAgents: backgroundWait)
            let script = try #require(AgentNudge.script("please resume", paneID: "%1", quietSeconds: 30,
                                                        tmux: ["/bin/sh", "-c", fakeTmux, "tmux"],
                                                        expected: expected, processRoot: proc.path))
            let verdict = try AgentNudge.parse(Self.sh(script, remote: true)).get()
            let keys = (try? String(contentsOf: received, encoding: .utf8)) ?? ""
            return (verdict, keys)
        }

        let valid = try run(screen: connection)
        #expect(valid.0 == .sent && valid.1.contains("-l -- please resume") && valid.1.contains("Enter"))
        let blocked = try run(screen: restricted)
        #expect(blocked.0 == .changed && blocked.1.isEmpty)
        let replaced = try run(screen: connection, ticks: 11)
        #expect(replaced.0 == .changed && replaced.1.isEmpty)
        let draft = try run(screen: "■ Stream disconnected before completion\n› half a message\n")
        #expect(draft.0 == .draft && draft.1.isEmpty)
        let changed = try run(screen: connection, afterTyping: restricted)
        #expect(changed.0 == .changed && changed.1.contains("-l -- please resume") && !changed.1.contains("Enter"))
        let missingMatch = try run(screen: connection, matchText: "Different connection failure")
        #expect(missingMatch.0 == .changed && missingMatch.1.isEmpty)
        let confirmedMatch = try run(screen: connection, matchText: "connection reset by peer")
        #expect(confirmedMatch.0 == .sent)
        let userAuthorizedRestriction = try run(screen: restricted, scenario: .contentRestricted,
                                                matchText: "This content can’t be shown")
        #expect(userAuthorizedRestriction.0 == .sent)

        let waiting = """
        ● API Error: The response stopped arriving. The response above may be incomplete.

        ✻ Waiting for 1 background agent to finish
        ─────────────────
        ❯\u{a0}
        ─────────────────
        ⏵⏵ auto mode on · 1 background task · esc to interrupt
        """
        let typed = waiting.replacingOccurrences(of: "❯\u{a0}", with: "❯ please resume")
        let resumed = try run(screen: waiting, afterTyping: typed, scenario: .serviceError, backgroundWait: true)
        #expect(resumed.0 == .sent && resumed.1.contains("Enter"))
        let working = waiting.replacingOccurrences(of: "Waiting for 1 background agent to finish", with: "Working…")
        let recovered = try run(screen: waiting, afterTyping: working, scenario: .serviceError, backgroundWait: true)
        #expect(recovered.0 == .changed && !recovered.1.contains("Enter"))
        let manual = try run(screen: typed, scenario: .serviceError, backgroundWait: true)
        #expect(manual.0 == .draft && manual.1.isEmpty)

        // Claude 2.1.332. capture-pane -e preserves the dim placeholder,
        // while -J includes the task switcher and the updater as plain text.
        let placeholder = "Resend your message to try again"
        let prompt = "❯\u{a0}\(placeholder)"
        let screen = """
        ● API Error: The response stopped arriving. The response above may be incomplete.

        ✻ Waiting for 2 background agents to finish
                                     ✔ Update installed · Restart to update
        ───────────────── agent ─
        \(prompt)
        ─────────────────────────
            Opus 5.5 high │ ctx 38%
          ⏵⏵ auto mode on · 3 background tasks · ↓ to manage

          ● main
          ◯ general-purpose  waiting on 1 shell
          ◯ general-purpose  Searching
          ◯ general-purpose  Checking
        """
        for pane in [screen, screen + String(repeating: "\n  ◯ general-purpose  Working", count: 14)] {
            let styled = pane.replacingOccurrences(of: prompt, with: "\u{1b}[39m❯\u{a0}\u{1b}[2m\(placeholder)\u{1b}[0m")
            let submitted = pane.replacingOccurrences(of: prompt, with: "❯ please resume")
            let send = try run(screen: pane, attributes: styled, afterTyping: submitted,
                               scenario: .serviceError, backgroundWait: true)
            #expect(send.0 == .sent && send.1 == "send-keys -t %1 -l -- please resume\nsend-keys -t %1 Enter\n")
            let approval = try run(screen: pane, attributes: styled, afterTyping: submitted + "\nDo you want to proceed?",
                                   scenario: .serviceError, backgroundWait: true)
            #expect(approval.0 == .changed && !approval.1.contains("Enter"))
        }
        let plain = try run(screen: screen, scenario: .serviceError, backgroundWait: true)
        #expect(plain.0 == .draft && plain.1.isEmpty)
    }

    @Test(.enabled(if: tmuxPath != nil)) func freshMirrorDoesNotRestartTheCountdown() throws {
        let tmux = [Self.tmuxPath!, "-L", "agentmux-nudge-\(UUID().uuidString.prefix(8))", "-f", "/dev/null"]
        let command = ShellQuote.command(tmux)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("nudge-\(UUID().uuidString)")
        defer {
            _ = try? Self.sh(command + " kill-server")
            try? FileManager.default.removeItem(at: out)
        }
        let pane = try Self.sh(command + " new-session -d -P -F '#{pane_id}' -s t "
                               + ShellQuote.word("cat > " + ShellQuote.word(out.path)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = "abc123"
        let session = RemoteCommand.groupedSessionName(clientTag: tag)
        let client = Process()
        client.executableURL = URL(fileURLWithPath: tmux[0])
        client.arguments = Array(tmux.dropFirst()) + ["-C", "new-session", "-s", session, "-t", "t"]
        client.environment = ProcessInfo.processInfo.environment.filter { $0.key != "TMUX" }
        client.standardInput = Pipe()
        client.standardOutput = FileHandle.nullDevice
        try client.run()
        defer { if client.isRunning { client.terminate() } }
        let list = command + " list-clients -F '#{client_control_mode} #{session_name}'"
        for _ in 0..<40 {
            if try Self.sh(list).contains("1 \(session)") { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        try #require(try Self.sh(list).contains("1 \(session)"))
        func send(_ mirror: String?) throws -> AgentNudge.Outcome {
            let script = try #require(AgentNudge.script("continue", paneID: pane, quietSeconds: 30,
                                                       tmux: tmux, mirrorTag: mirror))
            return try AgentNudge.parse(Self.sh(script, remote: true)).get()
        }
        #expect(try send(nil) == .busy)
        #expect(try send("different") == .busy)
        #expect(try send(tag) == .sent)
        Thread.sleep(forTimeInterval: 0.2)
        #expect(try String(contentsOf: out, encoding: .utf8) == "continue\n")
    }

    @Test(.enabled(if: tmuxPath != nil)) func typesIntoAProgramButNeverAShell() throws {
        let tmux = [Self.tmuxPath!, "-L", "agentmux-nudge-\(UUID().uuidString.prefix(8))", "-f", "/dev/null"]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nudge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("typed.txt").path
        defer {
            _ = try? Self.sh(ShellQuote.command(tmux) + " kill-server")
            try? FileManager.default.removeItem(at: dir)
        }
        // A program reading its terminal (as an agent would) and a bare shell.
        _ = try Self.sh(ShellQuote.command(tmux) + " new-session -d -s t -x 80 -y 24 " + ShellQuote.word("cat > " + ShellQuote.word(out)))
        _ = try Self.sh(ShellQuote.command(tmux) + " new-window -d -t t /bin/sh")
        let panes = try Self.sh(ShellQuote.command(tmux) + " list-panes -s -t t -F '#{pane_id}'")
            .split(whereSeparator: \.isNewline).map(String.init)
        try #require(panes.count == 2)
        // Let both programs start, so tmux reports their commands.
        Thread.sleep(forTimeInterval: 0.5)

        let message = "continue, it's \"fine\" $HOME"
        let sent = try Self.sh(#require(AgentNudge.script(message, paneID: panes[0], quietSeconds: 30, tmux: tmux)), remote: true)
        #expect((try? AgentNudge.parse(sent).get()) == .sent)
        Thread.sleep(forTimeInterval: 0.5)
        #expect(try String(contentsOfFile: out, encoding: .utf8) == message + "\n")

        let shell = try Self.sh(#require(AgentNudge.script("continue", paneID: panes[1], quietSeconds: 30, tmux: tmux)), remote: true)
        #expect((try? AgentNudge.parse(shell).get()) == .gone)

        let missing = try Self.sh(#require(AgentNudge.script("continue", paneID: "%999", quietSeconds: 30, tmux: tmux)), remote: true)
        #expect((try? AgentNudge.parse(missing).get()) == .gone)
    }

    /// The input line is read with its attributes: dim text is the agent's
    /// placeholder (Claude's suggestion, Codex's "Explain this codebase"),
    /// plain text is a draft the message must not be appended to.
    @Test(.enabled(if: tmuxPath != nil)) func holdsOffOnlyForARealDraft() throws {
        let tmux = [Self.tmuxPath!, "-L", "agentmux-nudge-\(UUID().uuidString.prefix(8))", "-f", "/dev/null"]
        defer { _ = try? Self.sh(ShellQuote.command(tmux) + " kill-server") }
        let screens = [
            // As captured from Claude Code 2.1.31x after an API error: a sent
            // message in the history (grey background), the error, then the
            // input line, whose prompt is padded with a no-break space.
            "claude-empty": #"printf '\033[38;5;246m\033[48;5;237m❯ \033[38;5;231mcontinue\033[39m\n\033[38;5;220m●\033[39m API Error\n\033[39m❯\302\240\n'"#,
            "claude-empty-ascii": #"printf '\033[39m❯ \n'"#,
            "claude-suggestion": #"printf '\033[39m❯\302\240\033[2mwrite the tests next\033[0m\n'"#,
            "codex-placeholder": #"printf '\033[1m›\033[0m\033[48;2;30;30;30m \033[2mExplain this codebase\033[0m\033[48;2;30;30;30m\n'"#,
            "claude-draft": #"printf '\033[39m❯\302\240half a sentence\n'"#,
            "claude-draft-ascii": #"printf '\033[39m❯ half a sentence\n'"#,
            "codex-draft": #"printf '\033[1m›\033[0m\033[48;2;30;30;30m fix the build\033[0m\n'"#,
        ]
        var panes: [String: String] = [:]
        for (name, show) in screens {
            // `exec sleep` leaves a non-shell program in front, as an agent would be.
            let command = ShellQuote.word(show + "; exec sleep 60")
            let pane = try Self.sh(ShellQuote.command(tmux) + " new-session -d -P -F '#{pane_id}' -s \(name) -x 80 -y 24 \(command)")
            panes[name] = pane.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        Thread.sleep(forTimeInterval: 0.5)
        func outcome(_ name: String) throws -> AgentNudge.Outcome? {
            let script = try #require(AgentNudge.script("continue", paneID: panes[name]!, quietSeconds: 30, tmux: tmux))
            return try? AgentNudge.parse(Self.sh(script, remote: true)).get()
        }
        #expect(try outcome("claude-empty") == .sent)
        #expect(try outcome("claude-empty-ascii") == .sent)
        #expect(try outcome("claude-suggestion") == .sent)
        #expect(try outcome("codex-placeholder") == .sent)
        #expect(try outcome("claude-draft") == .draft)
        #expect(try outcome("claude-draft-ascii") == .draft)
        #expect(try outcome("codex-draft") == .draft)
    }

    /// `remote` runs the script as `docker exec` does in the containers: no
    /// locale set, so the C locale (where `tr` takes no no-break space as
    /// space). The tmux server itself keeps the normal environment.
    private static func sh(_ script: String, remote: Bool = false) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        var environment = ProcessInfo.processInfo.environment
        environment["TMUX"] = nil
        if remote {
            for key in environment.keys where key == "LANG" || key.hasPrefix("LC_") { environment[key] = nil }
        }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
