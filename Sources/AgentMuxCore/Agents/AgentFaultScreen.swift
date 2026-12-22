/// The poll and the final send check recognize the same terminal stop markers.
/// Only the fault code and an optional background-wait marker leave the container.
enum AgentFaultScreen {
    static let reader = #"""
    agent_fault_code() {
      LC_ALL=C awk -v agent="$1" '
        {
          line=$0
          gsub(/\302\240/, " ", line)
          sub(/^[[:space:]]+/, "", line)
          sub(/[[:space:]]+$/, "", line)
          # Claude can put the updater beside the spinner or on its own
          # line. Strip only that notice, never arbitrary intervening output.
          if (cutoff && !wait_prompt)
            sub(/[[:space:]]*(✔|✓) Update installed · Restart to update$/, "", line)
          # The task switcher below the input box uses the same bullet as
          # an assistant reply. Only discount rows in that specific footer.
          if (agent == "claude" && prompt && NR == prompt+1 && line ~ /^──/) below_input=1
          if (below_input && $0 ~ /^[[:space:]]+/) {
            if (line == "● main") {
              task_list=1
              task_rows++
              next
            }
            if (task_list && line ~ /^(◯|○) /) task_rows++
          }
          # Claude keeps reporting busy after a stream cutoff if a background
          # agent is still running. Require the live wait directly below the
          # error, followed by the input prompt, not an old wait in history.
          if (cutoff && line != "" && line !~ /^─/) {
            if (!waiting && line ~ /^[^[:alnum:][:space:]]+[[:space:]]+Waiting for [1-9][0-9]* background agents? to finish$/) {
              waiting=NR
            } else if (!wait_prompt && waiting && line ~ /^❯([[:space:]]|$)/) {
              wait_prompt=NR
            } else if (!wait_prompt || line ~ /^❯|will retry in|Retrying in|Waiting for API response/) {
              cutoff=waiting=wait_prompt=0
            }
          }
          if (line ~ /^(›|❯)([[:space:]]|$)/) {
            previous_prompt=prompt
            prompt=NR
            below_input=task_list=task_rows=0
          }
          if (line ~ /^(ⓘ|ℹ)?[[:space:]]*This content can[^[:space:]]*t be shown$/) {
            code="content_restricted"
            fault_line=NR
            next
          }
          if (agent == "codex" && line ~ /^■[[:space:]]+/) {
            sub(/^■[[:space:]]+/, "", line)
          } else if (agent == "claude" && line ~ /^(⎿|●|✖|∷)?[[:space:]]*API Error:[[:space:]]*/) {
            sub(/^(⎿|●|✖|∷)?[[:space:]]*API Error:[[:space:]]*/, "", line)
          } else if (agent == "claude" && line ~ /^(⎿|●)?[[:space:]]*Connection lost mid-response([[:space:].]|$)/) {
            sub(/^(⎿|●)?[[:space:]]*/, "", line)
          } else {
            if (line ~ /^(•|●) /) code=""
            next
          }
          if (code == "content_restricted") next
          fault_line=NR
          cutoff=waiting=wait_prompt=0
          message=tolower(line)
          if (message ~ /conversation interrupted/) code=""
          else if (message ~ /content (policy|filter|restriction)|safety (policy|filter|system)|security restriction/) code="content_restricted"
          else if (message ~ /usage limit|hit your .* limit/) code="usage_limit"
          else if (message ~ /^(stream disconnected before completion|connection lost mid-response|connection reset by peer|socket connection was closed|request timed out|eproto|econnreset|etimedout)([[:space:]:.]|$)/) code="connection_error"
          else if (message ~ /^(the )?response stopped arriving([[:space:].]|$)/) {
            code="service_error"
            cutoff=(agent == "claude")
          }
          else if (message ~ /^(unexpected status |http )?(500|502|503|504|529)([[:space:]:{]|$)/ ||
                   message ~ /"type"[[:space:]]*:[[:space:]]*"(overloaded_error|server_error)"/) code="service_error"
          else if (message ~ /(^|[^0-9])429([^0-9]|$)/) code="rate_limit"
          else if (message ~ /context window|context_length|unauthorized|invalid_request|bad request/) code="fatal"
          else code="error"
        }
        # A newer submitted prompt can leave the previous fault in scrollback.
        END {
          if (code != "" && fault_line > previous_prompt)
            print code (wait_prompt && NR-wait_prompt-task_rows < 16 ? " background" : "")
        }
      '
    }
    """#
}
