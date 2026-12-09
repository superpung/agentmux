import Foundation

/// Captures a preview on demand. Background checks return only match verdicts
/// for the literal text the user chose.
public enum TerminalRuleProbe {
    public struct Watch: Sendable {
        public let token: Int
        public let pane: String
        public let text: String

        public init(token: Int, pane: String, text: String) {
            self.token = token
            self.pane = pane
            self.text = text
        }
    }

    public struct Preview: Sendable, Equatable {
        public let screen: String

        /// Prefer a diagnostic heading above the current input. The suggestion
        /// is an actual line from this capture and can be replaced by the user.
        public var suggestedText: String {
            let rows = screen.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let prompts = rows.indices.filter { rows[$0].hasPrefix("›") || rows[$0].hasPrefix("❯") }
            let history = rows[(prompts.dropLast().last.map { $0 + 1 } ?? 0)..<(prompts.last ?? rows.count)]
            let lastResponse = history.lastIndex { ($0.hasPrefix("• ") || $0.hasPrefix("● ")) && !$0.contains("API Error:") }
            let candidates = history[(lastResponse ?? history.startIndex)...]
                .compactMap(TerminalRuleProbe.matchText)
                .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
            let diagnostic = candidates.last {
                $0.hasPrefix("■") || $0.hasPrefix("ⓘ") || $0.hasPrefix("ℹ") || $0.contains("API Error:")
            }
            return diagnostic ?? candidates.last ?? ""
        }
    }

    public static let maxMatchLength = 500

    public static func matchText(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= maxMatchLength, text.utf8.count <= 2048,
              !text.contains(where: \.isNewline),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { return nil }
        return text
    }

    /// Uses the inventory's tmux invocation, capturing each watched pane once.
    static func matchScript(_ watches: [Watch]) -> String {
        let valid = watches.filter { $0.token >= 0 && $0.pane.hasPrefix("%") && TmuxQuote.id($0.pane) != nil }
        return Dictionary(grouping: valid, by: \.pane).sorted { $0.key < $1.key }.compactMap { pane, group in
            let checks = group.compactMap { watch -> String? in
                guard let text = matchText(watch.text) else { return nil }
                return """
                case "$rule_screen" in
                  *\(ShellQuote.word(text))*) echo "@@rulematch \(watch.token) 1" ;;
                  *) echo "@@rulematch \(watch.token) 0" ;;
                esac
                """
            }.joined(separator: "\n")
            guard !checks.isEmpty else { return nil }
            return """
            if rule_screen=$(tm capture-pane -p -J -t \(ShellQuote.word(pane)) 2>/dev/null); then
            \(checks)
            fi
            """
        }.joined(separator: "\n")
    }

    public static func capture(host: HostConfig, target: TargetConfig, pane: String,
                               agent: AgentApproval.Agent, serverPID: Int, serverStart: Int,
                               containerID: String?) async -> Result<Preview, RemoteFailure> {
        guard pane.hasPrefix("%"), TmuxQuote.id(pane) != nil,
              agent.pid > 0, agent.startTicks > 0, serverPID > 0, serverStart > 0,
              target.kind != .docker || containerID != nil else {
            return .failure(RemoteFailure(.remoteCommandFailed, detail: "agent unavailable"))
        }
        var pinnedTarget = target
        if target.kind == .docker { pinnedTarget.container = containerID }
        do {
            let tm = ShellQuote.command(try pinnedTarget.executionContext().tmux.argv)
            let script = """
            pane=\(ShellQuote.word(pane))
            server=$(\(tm) display-message -p -t "$pane" '#{pid} #{start_time} #{pane_dead}' 2>/dev/null) || exit 0
            [ "$server" = "\(serverPID) \(serverStart) 0" ] || exit 0
            agent=/proc/\(agent.pid)
            ticks=$(sed 's/.*) //' "$agent/stat" 2>/dev/null | awk '$1 !~ /^[ZX]/ {print $20}')
            [ "$ticks" = "\(agent.startTicks)" ] || exit 0
            tr '\\0' '\\n' < "$agent/environ" 2>/dev/null | grep -Fxq "TMUX_PANE=$pane" || exit 0
            screen=$(\(tm) capture-pane -p -J -t "$pane" 2>/dev/null) || exit 0
            printf '@@automationPreview\\n'
            printf '%s\\n' "$screen" | tail -n 32 | head -c 12288
            """
            return await RemoteScript.run(script, host: host, target: pinnedTarget,
                                          timeoutSeconds: 10, stdoutLimit: 16 * 1024).flatMap(parsePreview)
        } catch {
            return .failure(RemoteFailure(.remoteCommandFailed, detail: "could not capture terminal"))
        }
    }

    static func parsePreview(_ output: String) -> Result<Preview, RemoteFailure> {
        let rows = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var first = rows.startIndex
        if rows.first?.hasPrefix("@@container ") == true { first = rows.index(after: first) }
        guard first < rows.endIndex, rows[first] == "@@automationPreview" else {
            return .failure(RemoteFailure(.protocolDesync, detail: "terminal preview unavailable"))
        }
        let screen = rows.dropFirst(first + 1).joined(separator: "\n")
            .trimmingCharacters(in: .newlines)
        return .success(Preview(screen: screen))
    }
}
