/// The poll and the final send check recognize the same terminal stop markers.
/// Only the resulting fault code leaves the container.
enum AgentFaultScreen {
    static let reader = #"""
    agent_fault_code() {
      LC_ALL=C awk -v agent="$1" '
        {
          line=$0
          sub(/^[[:space:]]+/, "", line)
          sub(/[[:space:]]+$/, "", line)
          if (line ~ /^(›|❯)([[:space:]]|$)/) {
            previous_prompt=prompt
            prompt=NR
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
          message=tolower(line)
          if (message ~ /conversation interrupted/) code=""
          else if (message ~ /content (policy|filter|restriction)|safety (policy|filter|system)|security restriction/) code="content_restricted"
          else if (message ~ /usage limit|hit your .* limit/) code="usage_limit"
          else if (message ~ /^(stream disconnected before completion|connection lost mid-response|connection reset by peer|socket connection was closed|request timed out|eproto|econnreset|etimedout)([[:space:]:.]|$)/) code="connection_error"
          else if (message ~ /^(the )?response stopped arriving([[:space:].]|$)/) code="service_error"
          else if (message ~ /^(unexpected status |http )?(500|502|503|504|529)([[:space:]:{]|$)/ ||
                   message ~ /"type"[[:space:]]*:[[:space:]]*"(overloaded_error|server_error)"/) code="service_error"
          else if (message ~ /(^|[^0-9])429([^0-9]|$)/) code="rate_limit"
          else if (message ~ /context window|context_length|unauthorized|invalid_request|bad request/) code="fatal"
          else code="error"
        }
        # A newer submitted prompt can leave the previous fault in scrollback.
        END { if (code != "" && fault_line > previous_prompt) print code }
      '
    }
    """#
}
