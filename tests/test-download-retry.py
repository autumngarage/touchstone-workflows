#!/usr/bin/env python3
"""A download that a check cannot do without is tried again: one refused request must not fail a good change."""
import pathlib
import re
import unittest

WORKFLOWS = pathlib.Path(__file__).resolve().parent.parent / ".github/workflows"


class DownloadRetryTest(unittest.TestCase):
    def test_required_downloads_retry(self):
        found = 0
        for path in sorted(WORKFLOWS.glob("*.yml")):
            text = path.read_text().replace("\\\n", " ")
            for line in text.splitlines():
                if "curl " not in line or "raw.githubusercontent.com" not in line:
                    continue
                if re.search(r"\bif ! ", line):
                    continue  # An optional download has its own fallback.
                found += 1
                self.assertIn("--retry", line, f"{path.name}: {line.strip()[:160]}")
        self.assertGreaterEqual(found, 3)


if __name__ == "__main__":
    unittest.main()
