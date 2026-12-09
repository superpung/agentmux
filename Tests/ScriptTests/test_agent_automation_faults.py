"""Exercise the classifier used during both inventory and message submission."""
from pathlib import Path
import subprocess
import textwrap
import unittest

SOURCE = Path(__file__).resolve().parents[2] / "Sources/AgentMuxCore/Agents/AgentFaultScreen.swift"
READER = textwrap.dedent(SOURCE.read_text().split('static let reader = #"""', 1)[1].split('"""#', 1)[0])


class AutomationFaultScreenTests(unittest.TestCase):
    def classify(self, screen, provider="codex"):
        result = subprocess.run(
            ["/bin/sh", "-c", READER + '\nagent_fault_code "$1"', "fault", provider],
            input=textwrap.dedent(screen), text=True, capture_output=True, check=True, timeout=5,
        )
        return result.stdout.strip()

    def test_restriction_card_overrides_an_earlier_retryable_error(self):
        self.assertEqual(self.classify("""
            ■ unexpected status 503 Service Unavailable
            ⓘThis content can’t be shown
              We take extra care with some cybersecurity requests.

            › Ask Codex to do anything
            GPT-5.6-Sol max fast · Ready · Context 57% left
            ← for agents · ? for shortcuts
        """), "content_restricted")

    def test_known_transient_failures(self):
        self.assertEqual(self.classify("""
            ■ Stream disconnected before completion: connection reset by peer
            › Ask Codex to do anything
        """), "connection_error")
        self.assertEqual(self.classify("""
            ⎿  API Error: 529 Overloaded
            ❯
        """, "claude"), "service_error")
        self.assertEqual(self.classify("""
            ∷ API Error: The response stopped arriving. The response above may be incomplete.
            ❯ Resend your message to try again
        """, "claude"), "service_error")

    def test_old_fault_clears_after_the_next_submitted_prompt(self):
        self.assertEqual(self.classify("""
            ■ unexpected status 503 Service Unavailable
            › A new message
            › Ask Codex to do anything
        """), "")

    def test_unknown_errors_and_rate_limits_have_their_own_codes(self):
        self.assertEqual(self.classify("■ The request stopped for an unknown reason.\n"), "error")
        self.assertEqual(self.classify("■ unexpected status 429 Too Many Requests\n"), "rate_limit")
        self.assertEqual(self.classify("■ You've hit your usage limit.\n"), "usage_limit")

    def test_completed_response_clears_old_stop(self):
        self.assertEqual(self.classify("""
            ⓘThis content can't be shown
            • Completed successfully.
            › Ask Codex to do anything
        """), "")
