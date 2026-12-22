import Foundation

/// Types a short message into an agent's prompt and submits it, for the
/// automated response. It holds off while anyone is typing in that
/// window and refuses when the pane has dropped back to a shell, where the
/// text would run as a command.
public enum AgentNudge {
    public enum Outcome: String, Sendable, Equatable {
        case sent
        /// A terminal showing this window had keyboard input within the quiet
        /// period. Control-mode clients (AgentMux's own mirrors) only set
        /// their activity on attach, so the app checks its mirrors itself.
        case busy
        /// The pane is gone or runs a shell now.
        case gone
        /// The agent's input line holds text the user has not sent, which
        /// the message would be appended to and submit with.
        case draft
        /// The active process, prompt or fault no longer matches this try.
        case changed
    }

    public static let maxMessageLength = 500

    public struct ExpectedStop: Sendable {
        public let agent: AgentApproval.Agent
        public let kind: AgentKind
        public let serverPID: Int
        public let serverStart: Int
        public let containerID: String?
        public let scenario: AgentFault.Scenario?
        public let matchText: String?
        public let waitingForBackgroundAgents: Bool

        public init(agent: AgentApproval.Agent, kind: AgentKind, serverPID: Int, serverStart: Int,
                    containerID: String?, scenario: AgentFault.Scenario? = nil, matchText: String? = nil,
                    waitingForBackgroundAgents: Bool = false) {
            self.agent = agent
            self.kind = kind
            self.serverPID = serverPID
            self.serverStart = serverStart
            self.containerID = containerID
            self.scenario = scenario
            self.matchText = matchText
            self.waitingForBackgroundAgents = waitingForBackgroundAgents
        }
    }

    /// One ordinary chat message, without terminal controls or CLI commands.
    public static func validatedMessage(_ message: String) -> String? {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maxMessageLength, !text.contains(where: \.isNewline),
              !text.hasPrefix("/"), !text.hasPrefix("!"),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return text
    }

    public static func send(_ message: String, host: HostConfig, target: TargetConfig, paneID: String,
                            expected: ExpectedStop, quietSeconds: Int = 30,
                            mirrorTag: String? = nil) async -> Result<Outcome, RemoteFailure> {
        guard target.access.allowsAttach, target.kind != .docker || expected.containerID != nil else {
            return .success(.changed)
        }
        var pinnedTarget = target
        if target.kind == .docker { pinnedTarget.container = expected.containerID }
        let tmux: TmuxInvocation
        do { tmux = try pinnedTarget.executionContext().tmux }
        catch { return .failure(RemoteFailure(.remoteCommandFailed, detail: "\(error)")) }
        guard let script = script(message, paneID: paneID, quietSeconds: quietSeconds, tmux: tmux.argv,
                                  expected: expected, mirrorTag: mirrorTag) else {
            return .failure(RemoteFailure(.remoteCommandFailed, detail: "invalid pane id or message"))
        }
        return await RemoteScript.run(script, host: host, target: pinnedTarget, timeoutSeconds: 20).flatMap(parse)
    }

    /// The shell script behind `send`, or nil for a bad pane id or message
    /// (empty, multi-line or too long).
    static func script(_ message: String, paneID: String, quietSeconds: Int, tmux argv: [String],
                       expected: ExpectedStop? = nil, processRoot: String = "/proc", mirrorTag: String? = nil) -> String? {
        guard TmuxQuote.id(paneID) != nil, paneID.hasPrefix("%"), let text = validatedMessage(message) else { return nil }
        let tm = ShellQuote.command(argv)
        let mirror = mirrorTag.map { RemoteCommand.groupedSessionName(clientTag: $0) } ?? ""
        let guarded = expected != nil
        let check: String
        if let expected {
            guard let script = stopCheck(expected, tmux: tm, processRoot: processRoot) else { return nil }
            check = script
        } else {
            check = ""
        }
        return """
        pane=\(ShellQuote.word(paneID))
        msg=\(ShellQuote.word(text))
        \(check)
        cmd=$(\(tm) display-message -p -t "$pane" '#{pane_current_command}' 2>/dev/null) || { echo "GONE"; exit 0; }
        case "$cmd" in ""|bash|zsh|sh|dash|ash|fish|tcsh|csh|ksh|-*) echo "GONE"; exit 0 ;; esac
        # Someone typed into this window recently, in a terminal attached to it.
        win=$(\(tm) display-message -p -t "$pane" '#{window_id}' 2>/dev/null)
        now=$(date +%s)
        # Our mirror records the attach time as activity. The app checks its
        # keys and pastes locally. Keep the quiet period for every other client.
        recent=$(\(tm) list-clients -F '#{client_activity} #{window_id} #{client_control_mode} #{session_name}' 2>/dev/null |
          awk -v w="$win" -v n="$now" -v q=\(quietSeconds) -v mirror=\(ShellQuote.word(mirror)) '
            mirror != "" && $3 == 1 && $4 == mirror { next }
            $2 == w && n-$1 < q { print "busy"; exit }
          ')
        [ -n "$recent" ] && { echo "BUSY"; exit 0; }
        # Unsent text in the input line (the last "❯" / "›" prompt line). Dim
        # text there is the agent's own placeholder or suggestion, not a draft,
        # so it is dropped with the escape codes. Claude pads its prompt with a
        # no-break space, which `tr` in the container's C locale does not count
        # as space. Only this verdict leaves.
        esc=$(printf '\\033')
        nbsp=$(printf '\\302\\240')
        draft=$(\(tm) capture-pane -e -p -t "$pane" 2>/dev/null | awk '/^(\\033\\[[0-9;:]*m)*[[:space:]]*(❯|›)/{l=$0} END{print l}' | sed -e "s/${esc}\\[2m[^${esc}]*//g" -e "s/${esc}\\[[0-9;:]*m//g" -e "s/${nbsp}//g" -e 's/❯//; s/›//' | tr -d '[:space:]')
        [ -n "$draft" ] && { echo "DRAFT"; exit 0; }
        \(guarded ? #"check_stop || { echo "CHANGED"; exit 0; }"# : "")
        \(tm) send-keys -t "$pane" -l -- "$msg" || { echo "ERR: could not type the message"; exit 1; }
        # A separate Enter, so the TUI takes the text as typed, not pasted.
        sleep 0.3
        \(guarded ? #"check_stop || { echo "CHANGED"; exit 0; }"# : "")
        \(tm) send-keys -t "$pane" Enter || { echo "ERR: could not submit the message"; exit 1; }
        echo "SENT"
        """
    }

    private static func stopCheck(_ expected: ExpectedStop, tmux tm: String, processRoot: String) -> String? {
        guard expected.kind.supportsApproval,
              expected.agent.pid > 0, expected.agent.startTicks > 0, expected.serverPID > 0, expected.serverStart > 0
        else { return nil }
        let provider = expected.kind == .codex ? "codex" : "claude"
        let process = ShellQuote.word("\(processRoot)/\(expected.agent.pid)")
        let backgroundWait = expected.waitingForBackgroundAgents && expected.kind == .claudeCode
            && expected.scenario == .serviceError
        var checks: [String] = []
        if let text = expected.matchText {
            guard TerminalRuleProbe.matchText(text) == text else { return nil }
            // For a user-created rule, the exact captured text is the
            // condition. It deliberately does not inherit the legacy
            // connection/service-only restriction.
            checks.append("case \"$screen\" in *\(ShellQuote.word(text))*) ;; *) return 1 ;; esac")
        }
        if expected.matchText == nil || backgroundWait {
            guard let scenario = expected.scenario, scenario.allowsMessage else { return nil }
            var code = scenario == .connectionError ? "connection_error" : "service_error"
            if backgroundWait { code += " background" }
            checks.append("[ \"$(printf '%s\\n' \"$screen\" | agent_fault_code \(provider))\" = \"\(code)\" ] || return 1")
        }
        // Esc can still interrupt Claude's background tasks after the main
        // response stopped. Require the live cutoff and wait on both checks.
        let escape = backgroundWait ? "esc to cancel" : "esc to (cancel|interrupt)"
        // The classifier already checked the prompt position for a background
        // wait. Keep all rows from that cutoff, even with a long task list.
        let footer = backgroundWait
            ? #"awk '/API Error:/{s=""} {s=s $0 "\n"} END{printf "%s",s}'"#
            : "tail -n 16"
        return """
        \(AgentFaultScreen.reader)
        check_stop() {
          identity=$(\(tm) display-message -p -t "$pane" '#{pid} #{start_time} #{pane_dead} #{pane_current_command}' 2>/dev/null) || return 1
          [ "$identity" = "\(expected.serverPID) \(expected.serverStart) 0 \(provider)" ] || return 1
          process=\(process)
          ticks=$(sed 's/.*) //' "$process/stat" 2>/dev/null | awk '$1 !~ /^[ZX]/ && $3 > 0 && $3 == $6 {print $20}')
          [ "$ticks" = "\(expected.agent.startTicks)" ] || return 1
          [ "$(cat "$process/comm" 2>/dev/null)" = "\(provider)" ] || return 1
          tr '\\0' '\\n' < "$process/environ" 2>/dev/null | grep -Fxq "TMUX_PANE=$pane" || return 1
          screen=$(\(tm) capture-pane -p -J -t "$pane" 2>/dev/null) || return 1
          \(checks.joined(separator: "\n"))
          footer=$(printf '%s\\n' "$screen" | \(footer))
          printf '%s\\n' "$footer" | grep -qiE '\(escape)| · (working|waiting)( ·|$)|waiting for your approval|do you want to proceed|would you like to (run|make)' && return 1
          printf '%s\\n' "$footer" | grep -qE '^[[:space:]]*\(provider == "codex" ? "›" : "❯")'
        }
        """
    }

    static func parse(_ output: String) -> Result<Outcome, RemoteFailure> {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains("SENT") { return .success(.sent) }
        if lines.contains("BUSY") { return .success(.busy) }
        if lines.contains("GONE") { return .success(.gone) }
        if lines.contains("DRAFT") { return .success(.draft) }
        if lines.contains("CHANGED") { return .success(.changed) }
        let detail = lines.last(where: { $0.hasPrefix("ERR:") }).map { String($0.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
        return .failure(RemoteFailure(.remoteCommandFailed, detail: detail ?? (output.isEmpty ? "no output" : output)))
    }
}
