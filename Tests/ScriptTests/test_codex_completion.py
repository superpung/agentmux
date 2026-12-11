"""Codex Done uses a matching live rollout and a successful terminal event."""

import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import textwrap
import unittest

SOURCE = Path(__file__).resolve().parents[2] / "Sources/AgentMuxCore/Agents/CodexCompletionProbe.swift"
READER = textwrap.dedent(SOURCE.read_text().split('static let reader = #"""', 1)[1].split('"""#', 1)[0])
THREAD = "00000000-0000-7000-8000-000000000001"
OTHER = "00000000-0000-7000-8000-000000000002"
TURN = "00000000-0000-7000-8000-000000000003"
CWD = "/work/code"
STAMP = "2026-12-11T07:06:05.785Z"


def run(command, *arguments):
    result = subprocess.run(
        ["/bin/sh", "-c", READER + "\n" + command, "codex-completion", *arguments],
        capture_output=True, text=True, timeout=5,
    )
    if result.returncode:
        raise AssertionError(result.stderr)
    return result.stdout.strip()


class CodexCompletionTests(unittest.TestCase):
    def select(self, slot, peers, rollouts, own=""):
        return run(
            'codextui=$2; codexsrv=$3; own=$4; find() { :; }; codex_open_rollouts() { printf "%s\\n" "$own"; }; codex_completion_source "$1"',
            slot, "\n".join(peers), "\n".join(rollouts), own,
        )

    def test_resume_uses_the_thread_instead_of_the_newest_rollout_for_the_cwd(self):
        slot = f"/cfg|{CWD}|%1|{THREAD}|101"
        rows = [f"/cfg|{CWD}|10|/live|{THREAD}|1", f"/cfg|{CWD}|99|/wrong|{OTHER}|1"]
        self.assertEqual(self.select(slot, [slot], rows), f"/live|{THREAD}")
        self.assertEqual(self.select(slot, [slot], rows[1:]), "")

    def test_shared_server_accepts_one_unclaimed_rollout_for_one_unnamed_pane(self):
        slot = f"/cfg|{CWD}|%1||101"
        peer = f"/cfg|{CWD}|%2|{OTHER}|102"
        rows = [f"/cfg|{CWD}|8|/live|{THREAD}|1", f"/cfg|{CWD}|11|/claimed|{OTHER}|1"]
        self.assertEqual(self.select(slot, [slot, peer], rows), f"/live|{THREAD}")
        self.assertEqual(self.select(slot, [slot, peer.replace(OTHER, "")], rows), "")

    def test_distinct_copies_of_the_same_thread_are_ambiguous(self):
        slot = f"/cfg|{CWD}|%1|{THREAD}|101"
        rows = [f"/cfg|{CWD}|10|/live|{THREAD}|1", f"/cfg|{CWD}|99|/another|{THREAD}|1"]
        self.assertEqual(self.select(slot, [slot], rows), "")

    @unittest.skipUnless(shutil.which("jq"), "jq is required")
    def test_turn_outcomes_use_only_structural_fields(self):
        with tempfile.TemporaryDirectory() as directory:
            rollout = Path(directory) / "rollout.jsonl"
            events = [
                {"type": "task_started", "turn_id": TURN},
                {"type": "task_complete", "turn_id": TURN, "last_agent_message": "private reply"},
                {"type": "task_complete", "turn_id": TURN, "error": {"message": "private error"}},
                {"type": "turn_aborted", "turn_id": TURN},
                {"type": "thread_settings_applied"},
            ]
            rollout.write_text("".join(json.dumps({"type": "event_msg", "timestamp": STAMP, "payload": p}) + "\n"
                                       for p in events))
            output = run('codex_recent_metadata "$1"', str(rollout))
            self.assertEqual(output.splitlines(), [
                f"T task_started {STAMP} {TURN} -",
                f"T task_complete {STAMP} {TURN} completed",
                f"T task_complete {STAMP} {TURN} -",
                f"T turn_aborted {STAMP} {TURN} -",
            ])
