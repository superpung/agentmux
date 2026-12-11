/// Unlike display metadata, completion cannot use the newest file in a
/// directory or a rollout whose creation time only resembles a process start.
enum CodexCompletionProbe {
    static let reader = #"""
    codex_open_rollouts() {
      ls -l "/proc/$1/fd" 2>/dev/null | grep -oE '/[^ ]*/sessions/[0-9]+/[0-9]+/[0-9]+/rollout-[^ ]*\.jsonl' | sort -u
    }

    # Only structural metadata leaves this helper. The native TUI and
    # app-server use cli and vscode; a nested agent has a different source.
    codex_rollout_metadata() {
      head -n 1 "$1" 2>/dev/null | jq -r '
        def uuid: (strings | select(test("^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$")) | ascii_downcase) // "-";
        (.payload.cwd // .cwd // "") + "|" +
        (if .type == "session_meta" and (.payload.source | IN("cli","vscode"))
         then (.payload.id | uuid) else "-" end)' 2>/dev/null
    }

    codex_one_rollout() {
      awk 'NF && !seen[$0]++ { row=$0; count++ } END { if(count == 1) print row }'
    }

    codex_completion_source() (
      IFS='|' read -r home cwd pane resume_id owner <<__AGENTMUX_TUI__
    $1
    __AGENTMUX_TUI__
      [ -n "$cwd" ] && [ -n "$owner" ] || exit 0

      # Prefer a file owned by the TUI itself, or its own app-server child.
      files=$(codex_open_rollouts "$owner" | while IFS= read -r file; do
        [ -f "$file" ] || continue
        meta=$(codex_rollout_metadata "$file")
        id=${meta##*|}
        [ -n "$id" ] && [ "$id" != "-" ] || continue
        if [ -n "$resume_id" ]; then [ "$id" = "$resume_id" ] || continue
        else [ "${meta%|*}" = "$cwd" ] || continue; fi
        printf '%s|%s\n' "$file" "$id"
      done)
      if [ -n "$files" ]; then printf '%s\n' "$files" | codex_one_rollout; exit 0; fi
      files=$(printf '%s\n' "$codexsrv" | awk -F'|' -v h="$home" -v c="$cwd" -v r="$resume_id" -v p="$owner" '
        $1==h && $6==p && $5!="" && $5!="-" && ((r!="" && $5==r) || (r=="" && $2==c)) {print $4 "|" $5}')
      if [ -n "$files" ]; then printf '%s\n' "$files" | codex_one_rollout; exit 0; fi

      if [ -n "$resume_id" ]; then
        # Explicit conversation identity outranks a cwd match, including after
        # account handoff when the live rollout is a continuation file.
        files=$(printf '%s\n' "$codexsrv" | awk -F'|' -v h="$home" -v r="$resume_id" '$1==h && $5==r{print $4 "|" $5}')
        if [ -n "$files" ]; then printf '%s\n' "$files" | codex_one_rollout; exit 0; fi
        find "$home/sessions/" -name "rollout-*-$resume_id.jsonl" -type f 2>/dev/null | while IFS= read -r file; do
          meta=$(codex_rollout_metadata "$file")
          [ "${meta##*|}" = "$resume_id" ] && printf '%s|%s\n' "$file" "$resume_id"
        done | codex_one_rollout
        exit 0
      fi

      # For a shared server, first exclude rollouts claimed by named resumes.
      # One remaining pane and one remaining live rollout are required.
      printf '%s\n%s\n%s\n' "$codextui" "--rollouts--" "$codexsrv" | awk -F'|' -v h="$home" -v c="$cwd" -v p="$pane" '
        $0=="--rollouts--" { reading_rollouts=1; next }
        !reading_rollouts && $1==h {
          if ($4!="") { claimed[$4]=1; named[$3]=1 }
          else if ($2==c) { unresolved[$3]=1 }
          next
        }
        reading_rollouts && $1==h && $2==c && $5!="" && $5!="-" && !claimed[$5] { choices[$4 "|" $5]=1 }
        END {
          for (pane in unresolved) if (!named[pane]) { count++; only=pane }
          if (count==1 && only==p) for (row in choices) print row
        }' | codex_one_rollout
    )

    # Only the bounded tail is needed. Record the terminal event's outcome
    # separately since a task_complete can also carry an error.
    codex_recent_metadata() {
      tail -n 500 "$1" 2>/dev/null | jq -rc '
        def timestamp: (strings | select(test("^[0-9T:Z+.-]{20,40}$"))) // "-";
        def turn_id: (strings | select(test("^[a-fA-F0-9]{8}(-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$"))) // "-";
        if .type=="event_msg" and (.payload.type | IN("task_started","task_complete","turn_aborted")) then
          "T "+.payload.type+" "+(.timestamp | timestamp)+" "+(.payload.turn_id | turn_id)
            +" "+(if .payload.type == "task_complete" and .payload.error == null then "completed" else "-" end)
        elif .type=="event_msg" and .payload.type=="token_count" then
          "U \(.payload.info.last_token_usage.input_tokens // 0) \(.payload.info.model_context_window // 0) \(.payload.rate_limits.primary.used_percent // "-")"
        else empty end' 2>/dev/null
    }
    """#
}
