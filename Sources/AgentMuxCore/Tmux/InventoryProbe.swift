import Foundation

/// The read-only inventory script run inside a target, and its parser.
///
/// The script only runs `tmux list-*` / `display-message -p`, one `ps` and
/// reads under `/proc`; it writes no files. Output is line based. tmux
/// escapes newlines in names but may pass tabs through, so no character is
/// a safe field separator: every untrusted text field is fetched by its own
/// `list-*` call as `<id> <value>` and split on the first space.
public enum InventoryProbe {
    /// What each CLI shows while it waits out an API retry: Claude above its
    /// input box ("Waiting for API response · will retry in 1m 33s",
    /// "Retrying in 5s"), Codex in its status line ("Reconnecting... 2/5",
    /// "Reconnecting... waiting for network"). Extended regexes for `grep -E`.
    static let claudeRetryPattern = "Waiting for API response|will retry in|Retrying in"
    static let codexRetryPattern = "Reconnecting\\.\\.\\.|waiting to retry"

    public static let maxProcessLines = 3000
    public static let maxAgentCandidates = 64

    /// `nonce` (ASCII letters and digits) marks the start and end of the
    /// output, so remote text can never fake the end of the probe.
    public static func script(tmux: TmuxInvocation, nonce: String, approvalAgents: [String: AgentApproval.Agent] = [:],
                              terminalRules: [TerminalRuleProbe.Watch] = []) -> String {
        precondition(!nonce.isEmpty && nonce.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
        let binary = ShellQuote.word(tmux.executable ?? "tmux")
        let flags = ShellQuote.command(Array(tmux.argv.dropFirst()))
        let approvalProbe = approvalAgents.isEmpty ? "" : AgentApproval.probeScript(tmux: tmux.argv, agents: approvalAgents)
        return """
        T=\(binary)
        tm() { "$T" \(flags) "$@"; }
        \(codexModelReader)
        \(AgentFaultScreen.reader)
        \(CodexCompletionProbe.reader)
        echo "@@begin 1 \(nonce)"
        echo "@@uid $(id -u 2>/dev/null)"
        echo "@@os $(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"' | head -n 1)"
        if ! command -v "$T" >/dev/null 2>&1; then echo "@@error tmux-not-found"; echo "@@end \(nonce)"; exit 0; fi
        echo "@@tmux $("$T" -V 2>&1 | head -n 1)"
        if ! server=$(tm display-message -p '#{pid} #{start_time} #{socket_path}' 2>&1); then
          echo "@@error tmux-server $(printf '%s' "$server" | head -n 1)"; echo "@@end \(nonce)"; exit 0
        fi
        echo "@@server $server"
        echo "@@section memberships"
        tm list-panes -a -F '#{session_id} #{window_id} #{pane_id} #{window_index} #{pane_index} #{pane_active} #{window_active}'
        echo "@@section panes"
        tm list-panes -a -F '#{pane_id} #{pane_pid} #{pane_dead} #{pane_width} #{pane_height}'
        echo "@@section session_name"
        tm list-sessions -F '#{session_id} #{session_name}'
        echo "@@section window_name"
        tm list-windows -a -F '#{window_id} #{window_name}'
        for field in pane_current_command pane_current_path pane_title; do
          echo "@@section $field"
          tm list-panes -a -F "#{pane_id} #{$field}"
        done
        command -v ps >/dev/null 2>&1 || echo "@@error ps-unavailable"
        procs=$( { tm list-panes -a -F 'P #{pane_id} #{pane_pid}'; ps -eo pid=,ppid=,stat=,comm= 2>/dev/null | sed 's/^ */S /'; } | awk '
          $1 == "P" { if (!($3 in pane)) pane[$3] = $2; next }
          $1 == "S" { parent[$2] = $3; stat[$2] = $4; c = $5; for (i = 6; i <= NF; i++) c = c " " $i; comm[$2] = c; order[++n] = $2; next }
          END {
            for (k = 1; k <= n; k++) {
              pid = order[k]; p = pid
              for (d = 0; d <= 6; d++) {
                if (p in pane) { print pane[p], d, pid, parent[pid], stat[pid], comm[pid]; break }
                if (!(p in parent)) break
                p = parent[p]
              }
            }
          }' | head -n \(maxProcessLines) )
        echo "@@section processes"
        printf '%s\\n' "$procs"
        echo "@@section agents"
        # Panes whose activity we already know from the session log; the screen
        # is not captured for these, which keeps tmux load (and any risk of a
        # tmux bug) low. A plain for-loop so logpanes survives each iteration.
        logpanes=" "
        # Precompute how many distinct Codex TUI panes share each (CODEX_HOME,
        # cwd). A TUI is a codex process bound to a tmux pane that is not the
        # shared app-server/daemon. When two or more share one home+cwd, a
        # single shared app-server holds all their rollouts with no per-pane
        # link, so a rollout found by fd cwd-match can't be tied to the right
        # pane; such panes are flagged ambiguous below and get no log/usage.
        codextui=$(for q in $(printf '%s\\n' "$procs" | awk '$6=="codex"{print $3}'); do
          case "$(tr '\\0' ' ' < "/proc/$q/cmdline" 2>/dev/null)" in *app-server*|*daemon*) continue ;; esac
          qpane=$(tr '\\0' '\\n' < "/proc/$q/environ" 2>/dev/null | sed -n 's/^TMUX_PANE=//p' | head -1)
          [ -n "$qpane" ] || continue
          qcwd=$(readlink "/proc/$q/cwd" 2>/dev/null)
          qch=$(tr '\\0' '\\n' < "/proc/$q/environ" 2>/dev/null | sed -n 's/^CODEX_HOME=//p' | head -1)
          qthread=$(tr '\\0' '\\n' < "/proc/$q/cmdline" 2>/dev/null | awk 'p == "resume" && length($0) == 36 && /^[0-9a-fA-F-]+$/ {print tolower($0); exit} {p=$0}')
          echo "${qch:-$HOME/.codex}|$qcwd|$qpane|$qthread|$q"
        done | sort -u)
        printf '%s\\n' "$codextui" | awk -F'|' 'length($4) == 36 {print "@@codexthread " $3 " " $4}'
        # Rollouts held open by Codex app-servers: home, cwd, mtime, path,
        # verified thread id (or "-"), and the app-server's parent PID.
        # Newer Codex keeps the live session's rollout in a shared app-server the
        # TUI does not hold, so a pane with no fd of its own still finds its
        # session here by (CODEX_HOME, cwd). Read only its metadata header.
        codexsrv=$(for qp in $(ps -eo pid=,ppid=,comm= 2>/dev/null | awk '$3=="codex"{print $1 ":" $2}'); do
          q=${qp%:*}; qparent=${qp#*:}
          # Scan ALL codex processes, not just tmux-pane descendants: the shared
          # app-server is often a daemon re-parented to pid 1, so it never
          # appears in the pane-descendant process list yet holds the live
          # rollouts the panes need for last-active/usage.
          case "$(tr '\\0' ' ' < "/proc/$q/cmdline" 2>/dev/null)" in *app-server*) ;; *) continue ;; esac
          qch=$(tr '\\0' '\\n' < "/proc/$q/environ" 2>/dev/null | sed -n 's/^CODEX_HOME=//p' | head -1)
          qch=${qch:-$HOME/.codex}
          codex_open_rollouts "$q" | while IFS= read -r rf; do
            [ -f "$rf" ] || continue
            meta=$(codex_rollout_metadata "$rf")
            mc=${meta%|*}; tid=${meta##*|}
            [ -n "$mc" ] && echo "$qch|$mc|$(stat -c %Y "$rf" 2>/dev/null)|$rf|$tid|$qparent"
          done
        done)
        for pid in $(printf '%s\\n' "$procs" | awk '$5 !~ /^Z/ && $6 ~ /^(codex|claude|agy|node|bun|deno)$/ { print $3 }' | head -n \(maxAgentCandidates)); do
          agent_comm=$(cat "/proc/$pid/comm" 2>/dev/null)
          echo "@@agent $pid"
          echo "exe $(readlink "/proc/$pid/exe" 2>/dev/null)"
          # Antigravity's executable identifies it without reading prompt arguments.
          if [ "$agent_comm" != agy ]; then
            tr '\\0\\n' '\\n ' < "/proc/$pid/cmdline" 2>/dev/null | head -n 2 | cut -c1-160 | sed 's/^/arg /'
          fi
          tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null | grep -E '^(CODEX_HOME|CLAUDE_CONFIG_DIR|TMUX_PANE)=' | cut -c1-300 | sed 's/^/env /'
          start_ticks=$(sed 's/.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f20)
          echo "start $start_ticks"
          # Claude session log state — structural only (event type/subtype +
          # mtime age), never message content. Located by the process's own
          # session (see below); the newest file in the dir is wrong when
          # agents share a project dir.
          if [ "$agent_comm" = claude ] && command -v jq >/dev/null 2>&1; then
            clpane=$(tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^TMUX_PANE=//p' | head -1)
            # Locate this pane's AgentMux status-line sidecar (our own file,
            # matched by tmux pane; freshest wins). It carries the rate-limit
            # windows and context% that the transcript cannot — and nothing else
            # we trust (see the note at the consumer below). Only our own status
            # files are read here, never the conversation.
            scdir="${AGENTMUX_STATUS_DIR:-$HOME/.agentmux/status}"
            sc=""
            [ -n "$clpane" ] && [ -d "$scdir" ] && sc=$(for j in "$scdir"/*.json; do
              [ -f "$j" ] || continue
              [ "$(jq -r '.tmux_pane // empty' "$j" 2>/dev/null)" = "$clpane" ] && echo "$(jq -r '.updated_at // 0' "$j" 2>/dev/null) $j"
            done 2>/dev/null | sort -rn | head -n 1 | sed 's/^[0-9][0-9]* //')
            # Status-line sidecar (our own file, never the conversation): the
            # ONLY source of Claude's rate-limit windows (5h/7d) and its own
            # context%, which the transcript does not record. Last-active,
            # activity and model come from the transcript below, NOT from here:
            # the sidecar's updated_at tracks status-line *renders*, and a config
            # change (e.g. installing this very script) renders once with no real
            # turn, which would wrongly reset every idle agent's "last active" to
            # deploy time.
            if [ -n "$sc" ] && [ -f "$sc" ]; then
              row=$(jq -r '[(.context.used_percentage // -1 | floor),(.rate_limits.five_hour.used_percentage // -1 | floor),(.rate_limits.seven_day.used_percentage // -1 | floor),(.rate_limits.five_hour.resets_at // "-"),(.rate_limits.seven_day.resets_at // "-")] | @tsv' "$sc" 2>/dev/null)
              sctx=$(printf '%s' "$row" | cut -f1); s5=$(printf '%s' "$row" | cut -f2); s7=$(printf '%s' "$row" | cut -f3)
              r5=$(printf '%s' "$row" | cut -f4); r7=$(printf '%s' "$row" | cut -f5)
              echo "@@limits $clpane ${sctx:--1} ${s5:--1} ${s7:--1} ${r5:--} ${r7:--}"
            fi
            res=$(tr '\\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -oE -- '--resume [0-9a-f-]{36}' | head -1 | awk '{print $2}')
            ccfg=$(tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^CLAUDE_CONFIG_DIR=//p' | head -1)
            ccfg=${ccfg:-$HOME/.claude}
            # Non-secret account identity (oauthAccount.accountUuid, never the
            # token) to merge the same login across config dirs; absent for many
            # dirs, which then fall back to (container + dir) in the dashboard.
            cacct=$(jq -r '.oauthAccount.accountUuid // empty' "$ccfg/.claude.json" 2>/dev/null)
            [ -n "$clpane" ] && [ -n "$cacct" ] && echo "@@account $clpane claude:$cacct"
            cenc=$(readlink "/proc/$pid/cwd" 2>/dev/null | sed 's#/#-#g')
            # The process's session: Claude's own per-process record
            # (sessions/<pid>.json, kept current by Claude), else the --resume
            # id on the cmdline. Only the id is read. Without either (an older
            # Claude, or a session with no turn yet) fall back to the newest
            # .jsonl in the pane's project dir, which is wrong when agents share
            # that dir (all account dirs link one projects store).
            crec=$(jq -r '[(.sessionId // ""), (.status // ""), (.waitingFor // "" | gsub("[\\t\\n]"; " "))] | @tsv' "$ccfg/sessions/$pid.json" 2>/dev/null)
            csid=$(printf '%s' "$crec" | cut -f1)
            # Claude's own state from the same record (busy / idle / waiting),
            # which outranks every screen or log guess. What it waits for can
            # name a file or command, so only its class leaves: a question or
            # an open dialog is input, anything else (a permission, worker or
            # sandbox request) is an approval.
            clst=$(printf '%s' "$crec" | cut -f2)
            clwf=$(printf '%s' "$crec" | cut -f3)
            case "$clst" in
              waiting) case "$clwf" in *input*|"dialog open") clst=waiting-input ;; *) clst=waiting-approval ;; esac ;;
              busy|idle) ;;
              *) clst="" ;;
            esac
            [ -n "$clpane" ] && [ -n "$clst" ] && { echo "@@agentstate $clpane $clst"; logpanes="$logpanes$clpane "; }
            # A busy Claude waiting out an API retry says so just above its
            # input box ("Waiting for API response · will retry in 1m 33s").
            # Only the yes/no leaves.
            [ -n "$clpane" ] && [ "$clst" = busy ] && tm capture-pane -p -t "$clpane" 2>/dev/null | tail -n 15 | grep -qE '\(claudeRetryPattern)' && echo "@@retrying $clpane"
            lf=""
            for cand in "$csid" "$res"; do
              case "$cand" in ""|*[!0-9a-fA-F-]*) continue ;; esac
              [ -f "$ccfg/projects/$cenc/$cand.jsonl" ] && { lf="$ccfg/projects/$cenc/$cand.jsonl"; break; }
            done
            [ -z "$lf" ] && lf=$(ls -t "$ccfg/projects/$cenc/"*.jsonl 2>/dev/null | head -n 1)
            if [ -n "$lf" ] && [ -f "$lf" ]; then
              clpane=$(tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^TMUX_PANE=//p' | head -1)
              # Follow Claude's continuation chain. When a resumed session is
              # compacted it writes {"type":"continued-in","continuedInSessionId":
              # "<next>"} right after its last real turn and moves new turns to
              # <next>, while the old file keeps only bookkeeping and the --resume
              # id on the cmdline stays stale. Read the file once (reversed) to get
              # the last real turn AND any continuation pointer (the awk stops at
              # the first turn from the end, so idle/non-continued files cost the
              # same as before), hopping to the live successor so active/usage/
              # model are not read from the stale file. When the last turn is an
              # API error, it also reads on (at most 400 turns) to the last tool
              # result before it: whether that moved since the previous error
              # tells a continue that got work done from one that failed again.
              # Timestamps/ids and record types only.
              rts=""; re=""; pts=""; hop=0
              while [ -f "$lf" ] && [ "$hop" -lt 10 ]; do
                chain=$(tac "$lf" 2>/dev/null | jq -rc 'if .type=="continued-in" then "C "+(.continuedInSessionId // "") elif (.type=="assistant" or .type=="user") then "T "+(.timestamp // "")+" "+(if .isApiErrorMessage then (.error // "unknown")+","+(.quotaLimits.status // "-")+","+((.quotaLimits.resetsAt // "-")|tostring)+","+(.quotaLimits.rateLimitType // "-") else "-" end)+" "+(if .type=="user" and (.message.content|type)=="array" and any(.message.content[]; .type? == "tool_result") then "R" else "-" end) else empty end' 2>/dev/null | awk '/^C /{if(t=="")c=$2; next} /^T /{if(t==""){t=$2" "$3; if($3=="-")exit; next} if($4=="R"){p=$2; exit} if(++n>400)exit} END{if(t!=""){print "T "t; print "C "c; if(p!="")print "P "p}}')
                rts=$(echo "$chain" | sed -n 's/^T //p' | cut -d' ' -f1)
                pts=$(echo "$chain" | sed -n 's/^P //p')
                cerr=$(echo "$chain" | sed -n 's/^T //p' | cut -d' ' -f2)
                re=$(date -d "$rts" +%s 2>/dev/null)
                { [ -n "$re" ] && [ $(( $(date +%s) - re )) -lt 3600 ]; } && break
                nxt=$(echo "$chain" | sed -n 's/^C //p')
                [ -n "$nxt" ] || break
                nf="$ccfg/projects/$cenc/$nxt.jsonl"
                { [ -f "$nf" ] && [ "$nf" != "$lf" ]; } || break
                lf="$nf"; hop=$((hop+1))
              done
              lage=$(( $(date +%s) - $(stat -c %Y "$lf" 2>/dev/null) ))
              ev=$(tail -n 1 "$lf" 2>/dev/null | jq -r '(.type)+"/"+(.subtype // "")' 2>/dev/null)
              echo "log $ev $lage"
              # Only a written turn-end marker is definitive enough to skip the
              # screen. A trailing assistant/user record (e.g. a tool_result) can
              # sit at the end of the log while the agent is idle at the prompt,
              # so those panes still need the screen to tell working from waiting.
              case "$ev" in */turn_duration) [ -n "$clpane" ] && logpanes="$logpanes$clpane " ;; esac
              # The last real turn record is an API error (written once Claude's
              # own retries are spent), so the turn stopped on it. Only the
              # error code and quota fields are read, never the message.
              pe=""; [ -n "$pts" ] && pe=$(date -d "$pts" +%s 2>/dev/null)
              if [ -n "$clpane" ] && [ -n "$cerr" ] && [ "$cerr" != "-" ]; then
                wait_marker=""
                case "${cerr%%,*}" in
                  server_error|unknown|overloaded_error|api_error|timeout)
                    livecode=$(tm capture-pane -p -J -t "$clpane" 2>/dev/null | agent_fault_code claude)
                    # Only override busy for the process's own transcript.
                    # A sibling in this directory may have a newer log.
                    if [ "$livecode" = "service_error background" ]; then
                      livecode=service_error
                      if [ -n "$csid" ] && [ "$lf" = "$ccfg/projects/$cenc/$csid.jsonl" ]; then
                        wait_marker=" background"
                      fi
                    fi
                    case "$livecode" in
                      connection_error|service_error|content_restricted) cerr="$livecode,${cerr#*,}" ;;
                    esac ;;
                esac
                echo "@@fault $clpane claude $(printf '%s' "$cerr" | tr ',' ' ') ${re:--} ${pe:--}$wait_marker"
              fi
              [ -n "$clpane" ] && [ -n "$re" ] && echo "@@active $clpane $(( $(date +%s) - re ))"
              # Context size = the last assistant turn's prompt (input + cached +
              # cache-creation tokens), from a bounded tail. Numbers only.
              cctx=$(tail -n 200 "$lf" 2>/dev/null | jq -r 'select(.type=="assistant") | ((.message.usage.input_tokens // 0)+(.message.usage.cache_read_input_tokens // 0)+(.message.usage.cache_creation_input_tokens // 0))' 2>/dev/null | grep -E '^[0-9]+$' | tail -n 1)
              [ -n "$clpane" ] && [ -n "$cctx" ] && [ "$cctx" -gt 0 ] && echo "@@usage $clpane $cctx - -"
              # Current model + reasoning effort = the last assistant turn's
              # fields (metadata only), emitted as "<model> <effort>".
              # An API error record carries the model "<synthetic>"; skip it.
              cmodel=$(tail -n 200 "$lf" 2>/dev/null | jq -r 'select(.type=="assistant" and .message.model != "<synthetic>") | (.message.model // "-")+" "+(.perTurnEffort // .effort // "-")' 2>/dev/null | grep -v '^- ' | tail -n 1)
              [ -n "$clpane" ] && [ -n "$cmodel" ] && echo "@@model $clpane $cmodel"
            fi
          fi
          # Codex session log — structural only. The process keeps its rollout
          # JSONL open, so its fd gives the exact active file. One bounded tail +
          # one jq pass extracts both the last turn boundary (task_started =
          # working; task_complete / turn_aborted = idle) and the last
          # token_count usage. A boundary older than the window yields no verdict
          # and falls back to the screen rule; reading only the last 500 lines
          # keeps the probe fast on multi-MB rollouts.
          if [ "$agent_comm" = codex ] && command -v jq >/dev/null 2>&1; then
            cpane=$(tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^TMUX_PANE=//p' | head -1)
            # Newer Codex runs a shared `codex app-server` daemon that holds the
            # rollout fds of several live sessions at once — including other
            # panes' — while the TUI itself holds none. Tie the rollout to this
            # pane by the session's own working dir (session_meta.cwd = the
            # process cwd) and, among matches, the most recently written file.
            # But cwd is not unique: when two Codex TUIs share a CODEX_HOME and
            # cwd, the shared daemon's rollouts can't be mapped back to a pane,
            # and "newest" would hand an idle pane its busy sibling's rollout.
            # So skip fd-based attribution when this (home,cwd) has >1 TUI; only
            # the resume-id path below (unambiguous) is kept, and activity then
            # comes from the per-pane title spinner / screen instead. Only the
            # cwd field is read, never content.
            pcwd=$(readlink "/proc/$pid/cwd" 2>/dev/null)
            pch=$(tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^CODEX_HOME=//p' | head -1)
            # Non-secret account id (tokens.account_id, never the token itself)
            # to merge the same Codex login across homes/containers.
            cacct=$(jq -r '.tokens.account_id // empty' "${pch:-$HOME/.codex}/auth.json" 2>/dev/null)
            [ -n "$cpane" ] && [ -n "$cacct" ] && echo "@@account $cpane codex:$cacct"
            nsib=$(printf '%s\\n' "$codextui" | awk -F'|' -v h="${pch:-$HOME/.codex}" -v c="$pcwd" '$1==h && $2==c{print $3}' | sort -u | wc -l)
            slot=$(printf '%s\\n' "$codextui" | awk -F'|' -v p="$pid" '$5==p{print; exit}')
            verified=""
            [ -n "$slot" ] && verified=$(codex_completion_source "$slot")
            crf=${verified%|*}
            if [ -z "$crf" ] && [ "${nsib:-0}" -le 1 ]; then
              crf=$(ls -l "/proc/$pid/fd" 2>/dev/null | grep -oE '/[^ ]*/sessions/[0-9]+/[0-9]+/[0-9]+/rollout-[^ ]*\\.jsonl' | sort -u | while read -r rf; do
                [ -f "$rf" ] && [ -n "$pcwd" ] || continue
                mcwd=$(head -n 1 "$rf" 2>/dev/null | jq -r '.payload.cwd // .cwd // empty' 2>/dev/null)
                [ "$mcwd" = "$pcwd" ] && stat -c '%Y %n' "$rf" 2>/dev/null
              done | sort -rn | head -n 1 | cut -d' ' -f2-)
              # The TUI holds no rollout fd (newer Codex): find the live session
              # in a shared app-server by (CODEX_HOME, cwd). Unambiguous here
              # because nsib<=1 means only this pane uses that home+cwd.
              if [ -z "$crf" ]; then
                crf=$(printf '%s\\n' "$codexsrv" | awk -F'|' -v h="${pch:-$HOME/.codex}" -v c="$pcwd" '$1==h && $2==c {print $3" "$4}' | sort -rn | head -n 1 | cut -d' ' -f2-)
              fi
            fi
            # No matching rollout fd (e.g. the TUI process holds none): locate
            # the file by the `resume <id>` on its cmdline — accurate per pane,
            # which also avoids reading another session's data by mistake.
            if [ -z "$crf" ]; then
              crid=$(tr '\\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -oE 'resume [0-9a-f-]{36}' | head -1 | awk '{print $2}')
              cch=$(tr '\\0' '\\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^CODEX_HOME=//p' | head -1)
              cch=${cch:-$HOME/.codex}
              # Trailing slash so find descends when sessions/ is itself a symlink
              # (homes whose sessions dir is linked to a canonical store); without
              # it find treats the symlinked start path as a file and matches none.
              [ -n "$crid" ] && crf=$(find "$cch/sessions/" -name "rollout-*-$crid.jsonl" 2>/dev/null | head -1)
            fi
            # Still nothing: a fresh `codex` (no resume id and no rollout fd of
            # its own) that shares its home+cwd with another session, so the
            # ambiguous app-server match above was skipped. A fresh session
            # creates a new rollout at startup, so among the app-server-held
            # rollouts for this (home,cwd) pick the one whose start time (encoded
            # in the filename) is nearest this process's start — unique per
            # process even with a sibling in the same dir. Only filenames and
            # timestamps are read, never content.
            if [ -z "$crf" ]; then
              clk=$(getconf CLK_TCK 2>/dev/null || echo 100)
              bt=$(awk '/^btime/{print $2}' /proc/stat 2>/dev/null)
              sb=$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null)
              if [ -n "$bt" ] && [ -n "$sb" ]; then
                pstart=$(( bt + sb / clk ))
                bestd=180
                for rf in $(printf '%s\\n' "$codexsrv" | awk -F'|' -v h="${pch:-$HOME/.codex}" -v c="$pcwd" '$1==h && $2==c{print $4}'); do
                  bn=${rf##*/}
                  rts=$(printf '%s' "$bn" | sed -nE 's/^rollout-([0-9]{4}-[0-9]{2}-[0-9]{2})T([0-9]{2})-([0-9]{2})-([0-9]{2})-.*/\\1 \\2:\\3:\\4/p')
                  [ -n "$rts" ] || continue
                  rs=$(date -d "$rts" +%s 2>/dev/null)
                  [ -n "$rs" ] || continue
                  d=$(( pstart - rs )); [ "$d" -lt 0 ] && d=$(( -d ))
                  if [ "$d" -le "$bestd" ]; then bestd=$d; crf=$rf; fi
                done
              fi
            fi
            cturn_at=""
            if [ -n "$cpane" ] && [ -n "$crf" ]; then
              sampled_at=$(date +%s.%N)
              cage=$(( $(date +%s) - $(stat -c %Y "$crf" 2>/dev/null) ))
              # Last active = the last real turn event, not the file mtime (Codex
              # keeps appending thread_settings_applied while idle). Falls back
              # to mtime if none is found. Only timestamps are read.
              rts=$(tac "$crf" 2>/dev/null | jq -r 'select((.type=="event_msg" and (.payload.type=="task_started" or .payload.type=="task_complete" or .payload.type=="turn_aborted" or .payload.type=="agent_message" or .payload.type=="item_completed")) or .type=="response_item") | .timestamp // empty' 2>/dev/null | head -n 1)
              re=$(date -d "$rts" +%s 2>/dev/null)
              cturn_at="$re"
              if [ -n "$re" ]; then echo "@@active $cpane $(( $(date +%s) - re ))"; else echo "@@active $cpane $cage"; fi
              recent=$(codex_recent_metadata "$crf")
              boundary=$(printf '%s\\n' "$recent" | sed -n 's/^T //p' | tail -n 1)
              read -r event event_at turn_id outcome <<__AGENTMUX_BOUNDARY__
        $boundary
        __AGENTMUX_BOUNDARY__
              cst=$(case "$event" in task_started) echo working ;; task_complete|turn_aborted) echo idle ;; esac)
              if [ -n "$cst" ]; then
                printf '@@logstate %s %s %s %s %s\\n' "$cpane" "$cst" "$cage" "$event" "$event_at"
                logpanes="$logpanes$cpane "
              fi
              if [ -n "$verified" ]; then
                completed_at="-"; completed_id="-"
                if [ "$outcome" = completed ]; then
                  completed_at="$event_at"; completed_id="$turn_id"
                fi
                printf '@@codexcompletion %s %s %s %s %s %s %s\\n' "$cpane" "$pid" "$start_ticks" "${verified##*|}" "$sampled_at" "$completed_at" "$completed_id"
              fi
              uvals=$(printf '%s\\n' "$recent" | grep '^U ' | tail -n 1 | cut -d' ' -f2-)
              [ -n "$uvals" ] && echo "@@usage $cpane $uvals"
              # Rate-limit windows for the status bar, bucketed by window length:
              # Codex's primary/secondary are not fixed to 5h/7d (e.g. a weekly-
              # only plan carries the 7-day window in primary), so classify by
              # window_minutes — <= 1 day is the 5-hour bar, longer is weekly.
              rl=$(tail -n 500 "$crf" 2>/dev/null | jq -rc 'select((.payload.type?)=="token_count") | .payload.rate_limits' 2>/dev/null | grep -v '^null$' | tail -n 1)
              if [ -n "$rl" ]; then
                h5=$(printf '%s' "$rl" | jq -r '[.primary,.secondary]|map(select(.!=null and .window_minutes!=null and .window_minutes<=1440))|last|.used_percent // empty' 2>/dev/null)
                d7=$(printf '%s' "$rl" | jq -r '[.primary,.secondary]|map(select(.!=null and .window_minutes!=null and .window_minutes>1440))|last|.used_percent // empty' 2>/dev/null)
                r5=$(printf '%s' "$rl" | jq -r '[.primary,.secondary]|map(select(.!=null and .window_minutes!=null and .window_minutes<=1440))|last|.resets_at // empty' 2>/dev/null)
                r7=$(printf '%s' "$rl" | jq -r '[.primary,.secondary]|map(select(.!=null and .window_minutes!=null and .window_minutes>1440))|last|.resets_at // empty' 2>/dev/null)
                { [ -n "$h5" ] || [ -n "$d7" ]; } && echo "@@limits $cpane - ${h5:--} ${d7:--} ${r5:--} ${r7:--}"
              fi
              cmodel=$(codex_model "$crf" "${pch:-$HOME/.codex}/config.toml")
              [ -n "$cmodel" ] && printf '@@model %s %s\\n' "$cpane" "$cmodel"
            fi
            # Codex reports stops in its native terminal error or restriction
            # card. Reduce these to known codes inside the container.
            if [ -n "$cpane" ]; then
              ccap=$(tm capture-pane -p -J -S -80 -t "$cpane" 2>/dev/null)
              # Reconnecting after a dropped stream, in its status line.
              printf '%s\\n' "$ccap" | tail -n 12 | grep -qE '\(codexRetryPattern)' && echo "@@retrying $cpane"
              ccode=$(printf '%s\\n' "$ccap" | agent_fault_code codex)
              if [ -n "$ccode" ]; then
                cpe=""; cpt=""; cstop_at=""
                case "$ccode" in connection_error|service_error)
                  # A new turn distinguishes two identical stops even when it
                  # finished between polls. With no rollout, use the screen alone.
                  cstop_at="$cturn_at"
                  [ -n "$crf" ] && cpt=$(tail -n 3000 "$crf" 2>/dev/null | jq -r 'select(.type=="response_item" and (.payload.type=="function_call_output" or .payload.type=="custom_tool_call_output")) | .timestamp // empty' 2>/dev/null | tail -n 1)
                  [ -n "$cpt" ] && cpe=$(date -d "$cpt" +%s 2>/dev/null) ;;
                esac
                echo "@@fault $cpane codex $ccode - - - ${cstop_at:--} ${cpe:--}"
              fi
            fi
          fi
        done
        echo "@@section screens"
        # Background activity needs only a status, not the conversation. The
        # screen is read here on the server and reduced to working/idle/unknown;
        # no screen content leaves the container. (The full screen is sent only
        # when the user opens a terminal to view it.)
        printf '%s\\n' "$procs" | awk '$6 ~ /^(codex|claude|node|bun|deno)$/ { print $1 }' | sort -u | head -n \(maxAgentCandidates) | while read -r pane; do
          [ -n "$pane" ] || continue
          # Skip panes whose activity the session log already settled — no need
          # to capture the screen for them.
          case "$logpanes" in
            *" $pane "*) echo "@@screenstate $pane - skippedForLog"; continue ;;
          esac
          if scr=$(tm capture-pane -p -t "$pane" 2>/dev/null); then
            # Working wins over a selection menu, which wins over a plain prompt.
            st=$(printf '%s\\n' "$scr" | tail -n 24 | awk '
              tolower($0) ~ /esc to interrupt/ { interrupt=1 }
              /…[[:space:]]*\\([0-9]+[[:space:]]*[hHmMsS]/ { elapsed=1 }
              /^[[:space:]]*❯[[:space:]]+[0-9]+\\.[[:space:]]/ { selection=1 }
              /· Ready ·/ { ready=1 }
              /^[[:space:]]*(❯|›)/ { prompt=1 }
              END {
                if (interrupt) print "working interrupt"
                else if (elapsed) print "working elapsed"
                else if (selection) print "waiting selection"
                else if (ready) print "idle ready"
                else if (prompt) print "idle prompt"
                else print "unknown noSignal"
              }')
          else
            st="unknown captureFailed"
          fi
          echo "@@screenstate $pane $st"
        done
        agyprocs=$(printf '%s\\n' "$procs" | awk '$5 !~ /^Z/ && $6 == "agy" { print $1, $3 }' | head -n \(maxAgentCandidates))
        if [ -n "$agyprocs" ] && command -v python3 >/dev/null 2>&1; then
          python3 - "$agyprocs" "$T" \(flags) <<'__AGENTMUX_ANTIGRAVITY__'
        \(AntigravityProbe.reader)
        __AGENTMUX_ANTIGRAVITY__
        fi
        # Per-pane progress files from the agentmux-progress wrapper (our own
        # small JSON, keyed by tmux pane; never the conversation).
        pgdir="${AGENTMUX_PROGRESS_DIR:-$HOME/.agentmux/progress}"
        if command -v python3 >/dev/null 2>&1; then
          python3 - "$pgdir" <<'__AGENTMUX_PROGRESS__'
        \(progressReader)
        __AGENTMUX_PROGRESS__
        elif [ -d "$pgdir" ]; then
          for pf in "$pgdir"/*.json; do
            [ -f "$pf" ] || continue
            j=$(tr -d '\\r\\n' < "$pf" 2>/dev/null)
            [ -n "$j" ] && printf '@@progress %s %s\\n' "$(basename "$pf" .json)" "$j"
          done
        fi
        \(approvalProbe)
        \(TerminalRuleProbe.matchScript(terminalRules))
        echo "@@end \(nonce)"

        """
    }

    /// A settings change may be recorded before the next turn. Read the latest
    /// of either kind and keep its model and effort together.
    static let codexModelReader = #"""
    codex_model() (
      runtime=$(tac "$1" 2>/dev/null | head -n 3000 | jq -nRr '
        def token: strings | select(length > 0 and (test("[[:space:][:cntrl:]]") | not));
        first(
          inputs | fromjson? | objects
          | (if .type == "turn_context" then
               .payload | [.model, .effort]
             elif .type == "event_msg" and .payload.type == "thread_settings_applied" then
               .payload.thread_settings | [.model, .reasoning_effort]
             else empty end)?
          | select(.[0] | token)
          | .[0] + " " + ((.[1] | token) // "-")
        )
      ' 2>/dev/null)
      if [ -n "$runtime" ]; then
        printf '%s\n' "$runtime"
        return 0
      fi

      # Legacy fallback for rollouts without recent runtime model metadata.
      model=$(head -n 1 "$1" 2>/dev/null | jq -r '
        select(.type == "session_meta")
        | (.payload.model? // .payload.base_instructions.provenance.model? // empty)
        | strings | select(length > 0 and (test("[[:space:][:cntrl:]]") | not))
      ' 2>/dev/null)
      [ -n "$model" ] || return 0
      effort=$(sed -nE 's/^[[:space:]]*model_reasoning_effort[[:space:]]*=[[:space:]]*"([a-z]+)".*/\1/p' "$2" 2>/dev/null | head -n 1)
      printf '%s %s\n' "$model" "${effort:--}"
    )
    """#

    /// Parses the output of `RemoteCommand.script` running `script(tmux:nonce:)`.
    public static func parse(_ output: String, nonce: String) throws -> InventorySnapshot {
        var snapshot = InventorySnapshot()
        var section: String?
        var begun = false
        var ended = false
        var currentAgent: Int?
        var sessionNames: [String: String] = [:]
        var windowNames: [String: String] = [:]
        var paneRows: [String: InventorySnapshot.Pane] = [:]
        var paneOrder: [String] = []
        var textFields: [String: [String: String]] = [:]
        var antigravitySessions: [Int: AntigravityProbe.Session] = [:]

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if !begun {
                if let rest = line.dropPrefix("@@container ") {
                    snapshot.container = parseContainer(rest)
                } else if line == "@@begin 1 \(nonce)" {
                    begun = true
                } else if !line.isEmpty {
                    // Anything else before the marker (a login banner, a shell
                    // rc printing) means stdout is not ours to parse.
                    throw RemoteFailure(.protocolDesync, detail: "unexpected output before probe: \(line)")
                }
                continue
            }
            if line == "@@end \(nonce)" {
                ended = true
                break
            }
            if let rest = line.dropPrefix("@@uid ") {
                snapshot.uid = Int(rest)
            } else if let rest = line.dropPrefix("@@os ") {
                snapshot.osID = rest.isEmpty ? nil : rest
            } else if let rest = line.dropPrefix("@@tmux ") {
                snapshot.tmuxVersion = rest
            } else if let rest = line.dropPrefix("@@server ") {
                snapshot.server = parseServer(rest)
            } else if let rest = line.dropPrefix("@@error ") {
                if rest == "tmux-not-found" {
                    snapshot.failure = RemoteFailure(.tmuxNotFound)
                } else if let message = rest.dropPrefix("tmux-server ") {
                    snapshot.failure = RemoteFailure.classifyTmuxServerError(message)
                } else if rest == "ps-unavailable" {
                    snapshot.processTableAvailable = false
                }
            } else if let rest = line.dropPrefix("@@section ") {
                section = rest
                currentAgent = nil
            } else if let rest = line.dropPrefix("@@screenstate ") {
                let fields = rest.split(separator: " ")
                if fields.count >= 2, isID(fields[0], "%") {
                    let pane = String(fields[0])
                    if fields[1] != "-" { snapshot.screenStates[pane] = String(fields[1]) }
                    if fields.count == 3 { snapshot.screenSignals[pane] = .init(rawValue: String(fields[2])) }
                }
            } else if let rest = line.dropPrefix("@@agentstate ") {
                let f = rest.split(separator: " ")
                if f.count == 2, isID(f[0], "%") { snapshot.agentStates[String(f[0])] = String(f[1]) }
            } else if let rest = line.dropPrefix("@@retrying ") {
                if isID(Substring(rest), "%") { snapshot.retrying.insert(rest) }
            } else if let rest = line.dropPrefix("@@approval "), let parsed = AgentApproval.parse(rest) {
                snapshot.approvals[parsed.pane] = parsed.request
            } else if let rest = line.dropPrefix("@@rulematch ") {
                let fields = rest.split(separator: " ")
                if fields.count == 2, let token = Int(fields[0]), token >= 0, fields[1] == "0" || fields[1] == "1" {
                    snapshot.terminalRuleMatches[token] = fields[1] == "1"
                }
            } else if let rest = line.dropPrefix("@@fault ") {
                let f = rest.split(separator: " ")
                if f.count >= 2, isID(f[0], "%"), let fault = AgentFault.parse(f.dropFirst()) {
                    snapshot.faults[String(f[0])] = fault
                }
            } else if let rest = line.dropPrefix("@@logstate ") {
                let fields = rest.split(separator: " ")
                if fields.count >= 2, isID(fields[0], "%") {
                    let pane = String(fields[0])
                    snapshot.logStates[pane] = String(fields[1])
                    if fields.count == 5, let event = InventorySnapshot.CodexTurn.Event(rawValue: String(fields[3])) {
                        let timestamp = fields[4]
                        let valid = (20 ... 40).contains(timestamp.utf8.count)
                            && timestamp.utf8.allSatisfy { (48 ... 57).contains($0) || "T:Z+.-".utf8.contains($0) }
                        snapshot.codexTurns[pane] = .init(event: event, timestamp: valid ? String(timestamp) : nil)
                    }
                }
            } else if let rest = line.dropPrefix("@@codexcompletion "), let sample = parseCodexCompletion(rest) {
                snapshot.codexCompletionSamples[sample.process.pid] = sample
            } else if let rest = line.dropPrefix("@@active ") {
                let f = rest.split(separator: " ")
                if f.count >= 2, isID(f[0], "%"), let seconds = Int(f[1]) {
                    snapshot.lastActiveSeconds[String(f[0])] = seconds
                }
            } else if let rest = line.dropPrefix("@@usage ") {
                let f = rest.split(separator: " ")
                if f.count >= 4, isID(f[0], "%") {
                    // Merge, don't replace: @@limits (context%/5h/7d) may have
                    // already populated this pane's usage, and a "-" field here
                    // means "unknown", which must not clobber what is there.
                    let pane = String(f[0])
                    var u = snapshot.usage[pane] ?? InventorySnapshot.AgentUsage()
                    if let t = Int(f[1]), t > 0 { u.contextTokens = t }
                    if let w = Int(f[2]), w > 0 { u.contextWindow = w }
                    if let r = Double(f[3]) { u.rateLimitPercent = r }
                    snapshot.usage[pane] = u
                }
            } else if let rest = line.dropPrefix("@@model ") {
                let f = rest.split(separator: " ")
                if f.count >= 2, isID(f[0], "%") {
                    snapshot.models[String(f[0])] = String(f[1])
                    if f.count >= 3, f[2] != "-" { snapshot.efforts[String(f[0])] = String(f[2]) }
                }
            } else if let rest = line.dropPrefix("@@limits ") {
                let f = rest.split(separator: " ")
                if f.count >= 4, isID(f[0], "%") {
                    let pane = String(f[0])
                    var u = snapshot.usage[pane] ?? InventorySnapshot.AgentUsage()
                    if let c = Double(f[1]), c >= 0 { u.contextPercent = c }
                    if let h = Double(f[2]), h >= 0 { u.fiveHourPercent = h }
                    if let d = Double(f[3]), d >= 0 { u.sevenDayPercent = d }
                    if f.count >= 6 {
                        if let r5 = Int(f[4]), r5 > 0 { u.fiveHourResetsAt = r5 }
                        if let r7 = Int(f[5]), r7 > 0 { u.sevenDayResetsAt = r7 }
                    }
                    snapshot.usage[pane] = u
                }
            } else if let rest = line.dropPrefix("@@account ") {
                let f = rest.split(separator: " ")
                if f.count >= 2, isID(f[0], "%") { snapshot.accounts[String(f[0])] = String(f[1]) }
            } else if let rest = line.dropPrefix("@@antigravity ") {
                let fields = rest.split(separator: " ", maxSplits: 1)
                if fields.count == 2, let pid = Int(fields[0]),
                   let session = try? JSONDecoder().decode(AntigravityProbe.Session.self, from: Data(fields[1].utf8)) {
                    antigravitySessions[pid] = session
                }
            } else if let rest = line.dropPrefix("@@progress ") {
                // "<file-key> <compact-json>": the key is the first token (the
                // progress file name, which may be a custom --id), the rest is
                // JSON (which may contain spaces). The job maps to an agent by the
                // JSON's own `pane` field, not this key.
                if let sp = rest.firstIndex(of: " ") {
                    let key = String(rest[..<sp])
                    let json = rest[rest.index(after: sp)...]
                    if let data = String(json).data(using: .utf8),
                       var p = try? JSONDecoder().decode(InventorySnapshot.AgentProgress.self, from: data) {
                        p.id = key
                        snapshot.progress[key] = p
                    }
                }
            } else if let rest = line.dropPrefix("@@codexthread ") {
                let fields = rest.split(separator: " ")
                if fields.count == 2, isID(fields[0], "%"),
                   let id = UUID(uuidString: String(fields[1]))?.uuidString.lowercased() {
                    snapshot.codexThreads[id, default: []].insert(String(fields[0]))
                }
            } else if let rest = line.dropPrefix("@@agent ") {
                currentAgent = Int(rest)
                if let pid = currentAgent {
                    snapshot.agents[pid] = InventorySnapshot.AgentEvidence(
                        pid: pid, executable: "", arguments: [], environment: [:], startTicks: nil
                    )
                }
            } else if line.isEmpty {
                continue
            } else if section == "agents", let pid = currentAgent {
                parseAgentLine(line, into: &snapshot.agents[pid]!)
            } else {
                switch section {
                case "memberships":
                    if let row = parseMembership(line) { snapshot.memberships.append(row) }
                case "panes":
                    if let pane = parsePane(line), paneRows[pane.id] == nil {
                        paneRows[pane.id] = pane
                        paneOrder.append(pane.id)
                    }
                case "session_name":
                    if let (id, value) = splitIDValue(line, prefix: "$") { sessionNames[id] = value }
                case "window_name":
                    if let (id, value) = splitIDValue(line, prefix: "@") { windowNames[id] = value }
                case "pane_current_command", "pane_current_path", "pane_title":
                    if let (id, value) = splitIDValue(line, prefix: "%") { textFields[section!, default: [:]][id] = value }
                case "processes":
                    if let node = parseProcess(line) { snapshot.processes.append(node) }
                default:
                    break
                }
            }
        }

        guard begun else {
            throw RemoteFailure(.protocolDesync, detail: "probe did not start")
        }
        guard ended else {
            throw RemoteFailure(.protocolDesync, detail: "probe output ended early")
        }

        var seenSessions = Set<String>()
        var seenWindows = Set<String>()
        for row in snapshot.memberships {
            if seenSessions.insert(row.sessionID).inserted {
                snapshot.sessions.append(.init(id: row.sessionID, name: sessionNames[row.sessionID] ?? ""))
            }
            if seenWindows.insert(row.windowID).inserted {
                snapshot.windows.append(.init(id: row.windowID, name: windowNames[row.windowID] ?? ""))
            }
        }
        snapshot.panes = paneOrder.compactMap { id in
            guard var pane = paneRows[id] else { return nil }
            pane.currentCommand = textFields["pane_current_command"]?[id] ?? ""
            pane.currentPath = textFields["pane_current_path"]?[id] ?? ""
            pane.title = textFields["pane_title"]?[id] ?? ""
            return pane
        }
        if !antigravitySessions.isEmpty { AntigravityProbe.apply(antigravitySessions, to: &snapshot) }
        snapshot.resolveProgressOwners()
        return snapshot
    }

    /// Read our progress files and recover missing thread metadata from a live
    /// job's environment only after verifying its PID incarnation. No files are
    /// changed, and neither agent configs nor conversations are opened.
    static let progressReader = #"""
    import heapq, itertools, json, os, re, sys
    from pathlib import Path
    root = Path(sys.argv[1])
    proc = Path(sys.argv[2]) if len(sys.argv) > 2 else Path('/proc')
    thread_pattern = r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}'

    def entries(path):
        try:
            with os.scandir(path) as found:
                yield from found
        except OSError:
            return

    def environment(pid):
        return dict(v.split(b'=', 1) for v in (proc / str(pid) / 'environ').read_bytes().split(b'\0') if b'=' in v)

    directories = {str(root.resolve())}

    def add_directory(value):
        if isinstance(value, str) and os.path.isabs(value) and len(directories) < 64:
            directories.add(str(Path(value).resolve()))

    # The reporter registers custom directories here, so completed runs remain
    # discoverable after their processes exit. No project tree is searched.
    registry = Path.home() / '.agentmux/progress-sources'
    for entry in itertools.islice(entries(registry), 128):
        try:
            if entry.name.endswith('.json') and entry.is_file(follow_symlinks=False) and entry.stat().st_size <= 8192:
                with open(entry.path) as f:
                    source = json.load(f)
                if isinstance(source, dict):
                    add_directory(source.get('directory'))
        except (OSError, ValueError, TypeError):
            continue

    # Compatibility for wrappers started before directory registration existed.
    # Inspect only Python/progress processes and the reporter's own entrypoint.
    for entry in itertools.islice(entries(proc), 8192):
        if not entry.name.isdigit():
            continue
        try:
            process = proc / entry.name
            comm = (process / 'comm').read_text().strip()
            if not re.fullmatch(r'(?:python[0-9.]*|agentmux-progre.*)', comm):
                continue
            with open(process / 'cmdline', 'rb') as f:
                args = f.read(4096).split(b'\0')
            if not any(os.path.basename(a) == b'agentmux-progress' for a in args[:2]):
                continue
            custom = environment(entry.name).get(b'AGENTMUX_PROGRESS_DIR')
            if custom:
                add_directory(os.fsdecode(custom))
        except (OSError, ValueError):
            continue

    def candidates():
        for directory in sorted(directories):
            for entry in entries(directory):
                key = entry.name[:-5]
                if not entry.name.endswith('.json') or not re.fullmatch(r'[A-Za-z0-9._%-]+', key):
                    continue
                try:
                    if not entry.is_file(follow_symlinks=False):
                        continue
                    stat = entry.stat()
                    if stat.st_size <= 1048576:
                        yield stat.st_mtime_ns, entry.path, key
                except OSError:
                    continue

    # Apply the payload budget AFTER selecting the newest reports, not to an
    # arbitrary filesystem prefix that can exclude every live job.
    seen = set()
    for modified, path, key in heapq.nlargest(256, candidates()):
        if key in seen:
            continue
        try:
            with open(path) as f:
                record = json.load(f)
            if not isinstance(record, dict):
                continue
            if not record.get('codex_thread_id'):
                pid, ticks = record.get('pid'), record.get('pid_start_ticks')
                if type(pid) is int and pid > 0 and type(ticks) is int:
                    try:
                        fields = (proc / str(pid) / 'stat').read_text().rsplit(')', 1)[1].split()
                        if int(fields[19]) == ticks:
                            env = environment(pid)
                            thread = env.get(b'CODEX_THREAD_ID', b'').decode('ascii', errors='ignore')
                            if re.fullmatch(thread_pattern, thread):
                                record['codex_thread_id'] = thread.lower()
                    except (OSError, ValueError, IndexError):
                        pass
            # Estimator internals are producer state, not inspector data.
            record.pop('_eta_samples', None)
            record.pop('_eta_key', None)
            print('@@progress', key, json.dumps(record, separators=(',', ':'), allow_nan=False))
            seen.add(key)
        except (OSError, ValueError, TypeError):
            continue
    """#

    // MARK: - Line parsers

    private static func parseCodexCompletion(_ rest: String) -> CodexCompletionTracker.Sample? {
        let fields = rest.split(separator: " ")
        guard fields.count == 7, isID(fields[0], "%"), let pid = Int(fields[1]), pid > 0,
              let ticks = Int(fields[2]), ticks > 0, let thread = UUID(uuidString: String(fields[3])),
              let observed = Double(fields[4]), observed.isFinite, observed > 0 else { return nil }

        var completion: CodexCompletionTracker.Completion?
        if fields[5] != "-" {
            let stamp = String(fields[5])
            let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
                ?? (try? Date.ISO8601FormatStyle().parse(stamp))
            if let date {
                completion = .init(at: date, turnID: UUID(uuidString: String(fields[6])))
            }
        }
        return .init(pane: String(fields[0]), process: .init(pid: pid, startTicks: ticks),
                     threadID: thread, observedAt: Date(timeIntervalSince1970: observed), completion: completion)
    }

    private static func parseContainer(_ text: String) -> InventorySnapshot.Container? {
        let fields = text.split(separator: " ")
        guard fields.count == 4, let pid = Int(fields[3]) else { return nil }
        return .init(id: String(fields[0]), status: String(fields[1]), startedAt: String(fields[2]), pid: pid)
    }

    private static func parseServer(_ text: String) -> InventorySnapshot.Server? {
        let fields = text.split(separator: " ", maxSplits: 2)
        guard fields.count == 3, let pid = Int(fields[0]), let start = Int(fields[1]) else { return nil }
        return .init(pid: pid, startTime: start, socketPath: String(fields[2]))
    }

    private static func parseMembership(_ line: String) -> InventorySnapshot.Membership? {
        let f = line.split(separator: " ")
        guard f.count == 7,
              isID(f[0], "$"), isID(f[1], "@"), isID(f[2], "%"),
              let windowIndex = Int(f[3]), let paneIndex = Int(f[4])
        else { return nil }
        return .init(
            sessionID: String(f[0]), windowID: String(f[1]), paneID: String(f[2]),
            windowIndex: windowIndex, paneIndex: paneIndex,
            paneActive: f[5] == "1", windowActive: f[6] == "1"
        )
    }

    private static func parsePane(_ line: String) -> InventorySnapshot.Pane? {
        let f = line.split(separator: " ")
        guard f.count == 5, isID(f[0], "%"),
              let pid = Int(f[1]), let width = Int(f[3]), let height = Int(f[4])
        else { return nil }
        return .init(
            id: String(f[0]), pid: pid, dead: f[2] == "1", width: width, height: height,
            currentCommand: "", currentPath: "", title: ""
        )
    }

    private static func parseProcess(_ line: String) -> InventorySnapshot.ProcessNode? {
        let f = line.split(separator: " ", maxSplits: 5)
        guard f.count == 6, isID(f[0], "%"),
              let depth = Int(f[1]), let pid = Int(f[2]), let ppid = Int(f[3])
        else { return nil }
        return .init(
            paneID: String(f[0]), depth: depth, pid: pid, ppid: ppid,
            state: String(f[4]), command: String(f[5])
        )
    }

    private static func parseAgentLine(_ line: String, into evidence: inout InventorySnapshot.AgentEvidence) {
        if let rest = line.dropPrefix("exe ") {
            evidence.executable = rest
        } else if line == "exe" {
            evidence.executable = ""
        } else if let rest = line.dropPrefix("arg ") {
            evidence.arguments.append(rest)
        } else if let rest = line.dropPrefix("env ") {
            if let equals = rest.firstIndex(of: "=") {
                evidence.environment[String(rest[..<equals])] = String(rest[rest.index(after: equals)...])
            }
        } else if let rest = line.dropPrefix("start ") {
            evidence.startTicks = Int(rest)
        } else if let rest = line.dropPrefix("log ") {
            let fields = rest.split(separator: " ")
            if let event = fields.first { evidence.logEvent = String(event) }
            if fields.count > 1 { evidence.logAgeSeconds = Int(fields[1]) }
        }
    }

    /// `<id> <value>`: the id is checked, the value is the rest of the line.
    private static func splitIDValue(_ line: String, prefix: Character) -> (String, String)? {
        guard let space = line.firstIndex(of: " ") else {
            return isID(Substring(line), prefix) ? (line, "") : nil
        }
        let id = line[..<space]
        guard isID(id, prefix) else { return nil }
        return (String(id), String(line[line.index(after: space)...]))
    }

    private static func isID(_ text: Substring, _ prefix: Character) -> Bool {
        text.first == prefix && text.count > 1 && text.dropFirst().allSatisfy(\.isASCII) && text.dropFirst().allSatisfy(\.isNumber)
    }
}

extension String {
    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
