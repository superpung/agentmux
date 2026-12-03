"""Exercise the model reader embedded in the read-only container probe."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

SOURCE = Path(__file__).resolve().parents[2] / "Sources/AgentMuxCore/Tmux/InventoryProbe.swift"
READER = textwrap.dedent(
    SOURCE.read_text().split('static let codexModelReader = #"""', 1)[1].split('"""#', 1)[0]
)
INITIAL = {
    "type": "session_meta",
    "payload": {"base_instructions": {"provenance": {"model": "gpt-6-astra"}}},
}


def turn(model, effort):
    return {"type": "turn_context", "payload": {"model": model, "effort": effort}}


def settings(model, effort):
    return {
        "type": "event_msg",
        "payload": {
            "type": "thread_settings_applied",
            "thread_settings": {"model": model, "reasoning_effort": effort},
        },
    }


@unittest.skipUnless(shutil.which("jq"), "requires jq")
class CodexModelTests(unittest.TestCase):
    def read_model(self, *events):
        with tempfile.TemporaryDirectory(prefix="agentmux-model-") as directory:
            rollout = Path(directory) / "rollout.jsonl"
            rollout.write_text("".join(json.dumps(event) + "\n" for event in (INITIAL, *events)))
            config = Path(directory) / "config.toml"
            config.write_text('model = "gpt-5.6-sol"\nmodel_reasoning_effort = "medium"\n')
            # BSD tail supplies reverse line order on the macOS test runner.
            reader = READER
            if sys.platform == "darwin" and not shutil.which("tac"):
                reader = 'tac() { tail -r "$@"; }\n' + reader
            result = subprocess.run(
                ["/bin/sh", "-c", reader + '\ncodex_model "$1" "$2"', "model", rollout, config],
                capture_output=True, text=True, check=True, timeout=5,
            )
            return result.stdout.strip()

    def test_recent_turn_overrides_initial_model_and_configured_effort(self):
        self.assertEqual(self.read_model(turn("gpt-5.6-sol", "xhigh")), "gpt-5.6-sol xhigh")

    def test_new_settings_override_previous_turn_before_another_turn(self):
        self.assertEqual(
            self.read_model(turn("gpt-5.6-sol", "xhigh"), settings("gpt-6.2-sol", "high")),
            "gpt-6.2-sol high",
        )

    def test_latest_turn_can_supersede_earlier_settings(self):
        self.assertEqual(
            self.read_model(settings("gpt-6.2-sol", "high"), turn("gpt-5.6-sol", "low")),
            "gpt-5.6-sol low",
        )

    def test_unrelated_records_and_missing_effort_do_not_supply_defaults(self):
        self.assertEqual(
            self.read_model(
                turn("gpt-5.6-sol", "xhigh"),
                settings("gpt-6.2-sol", None),
                {"type": "response_item", "payload": {"model": "ignore-this"}},
            ),
            "gpt-6.2-sol -",
        )

    def test_initial_metadata_still_supports_older_rollouts(self):
        self.assertEqual(self.read_model(), "gpt-6-astra medium")
