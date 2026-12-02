#!/usr/bin/env python3
"""The protected workflow's plan job and its pinned validation engine."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
workflow = json.loads(subprocess.check_output([
    "ruby", "-ryaml", "-rjson", "-e", "puts YAML.load_file(ARGV[0]).to_json",
    str(root / ".github/workflows/validate.yml"),
], text=True))
assert "workflow_call" in workflow.get("on", workflow.get("true", {}))
plan = next(s for s in workflow["jobs"]["plan"]["steps"] if s.get("id") == "plan")
assert plan["env"]["EVENT_NAME"] == "${{ github.event_name }}"
steps = workflow["jobs"]["validate-groups"]["steps"]
validate = next(s for s in steps if s.get("name") == "Run declared validation")
assert "if" not in validate, "a cache hit must never skip validation"
assert not any("swift" in (s.get("id", "") + s.get("name", "")).lower() for s in steps), "the Swift build cache is retired"
contract = json.loads((root / ".touchstone-source-contract.json").read_text())
pinned_hash = contract["validationEngine"]["sha256"]
assert validate["run"].count(f'touchstone_sha256="{pinned_hash}"') == 1

with tempfile.TemporaryDirectory() as temporary:
    directory = Path(temporary)
    # Group inventory captured from the pinned engine's schema-3 contract.
    groups = [{"name": name, "tasks": [name]} for name in ("checks", "swift-a", "swift-b")]
    validator = directory / "touchstone-run.sh"
    validator.write_text('#!/bin/sh\ncat "$PLAN_CONTRACT_FILE"\n')

    def plan_groups(event, contract):
        captured = directory / "contract.json"
        captured.write_text(json.dumps(contract))
        output = directory / "plan-output"
        output.write_text("")
        subprocess.run(["bash", "-c", plan["run"]], env=dict(
            os.environ, EVENT_NAME=event, RUNNER_TEMP=str(directory),
            GITHUB_WORKSPACE=str(directory), GITHUB_OUTPUT=str(output),
            PLAN_CONTRACT_FILE=str(captured)), check=True)
        return json.loads(dict(line.split("=", 1) for line in output.read_text().splitlines())["matrix"])

    serial = {"include": [{"name": "all", "group": ""}]}
    for event in ("push", "workflow_call", "workflow_dispatch"):
        assert plan_groups(event, {"schema": 3, "groups": groups}) == serial, event
    sharded = {"include": [{"name": group["name"], "group": group["name"]} for group in groups]}
    for event in ("pull_request", "merge_group"):
        assert plan_groups(event, {"schema": 3, "groups": groups}) == sharded, event
        for legacy in ({}, {"groups": []}):
            assert plan_groups(event, legacy) == serial, (event, legacy)
print("validate plan ok")
