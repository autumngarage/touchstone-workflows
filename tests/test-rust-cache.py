#!/usr/bin/env python3
"""The protected workflow's Rust build cache: opt-in, restore-only off the default branch, per group."""
import json
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
workflow = json.loads(subprocess.check_output([
    "ruby", "-ryaml", "-rjson", "-e", "puts YAML.load_file(ARGV[0]).to_json",
    str(root / ".github/workflows/validate.yml"),
], text=True))
steps = workflow["jobs"]["validate-groups"]["steps"]
cache = next(s for s in steps if s.get("name") == "Rust build cache")
fetch = next(s for s in steps if s.get("name") == "Fetch pinned Touchstone validator")
validate = next(s for s in steps if s.get("name") == "Run declared validation")
assert cache["uses"] == "Swatinem/rust-cache@d1527c8f67ef9af357290475d4af4b0fab8f12e0", "pinned by commit"
assert cache["if"] == "vars.RUST_BUILD_CACHE == 'true' && runner.os == 'Linux' && runner.environment == 'github-hosted' && hashFiles('Cargo.lock') != ''"
assert steps.index(fetch) < steps.index(cache) < steps.index(validate)
assert "if" not in validate, "a cache hit must never skip validation"
with_ = cache["with"]
assert with_["shared-key"] == "validate-${{ matrix.group }}"
save = with_["save-if"]
for event in ("pull_request", "merge_group"):
    assert f"github.event_name != '{event}'" in save, event
assert "github.ref == format('refs/heads/{0}', github.event.repository.default_branch)" in save
assert "Cargo.lock" not in json.dumps(with_), "rust-cache already keys on the lockfile"
print("rust cache wiring ok")
