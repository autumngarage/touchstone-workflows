#!/usr/bin/env bash
set -euo pipefail

repo_root="${TOUCHSTONE_CONTRACT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
workflow="$repo_root/.github/workflows/validate.yml"
review_gate="$repo_root/.github/workflows/review-gate.yml"
delivery_evidence="$repo_root/.github/workflows/delivery-evidence.yml"
source_contract="$repo_root/.touchstone-source-contract.json"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_count() {
  expected="$1"
  pattern="$2"
  actual="$(grep -Ec -- "$pattern" "$workflow" || true)"
  [ "$actual" -eq "$expected" ] || fail "expected $expected match(es) for $pattern, found $actual"
}

assert_active_line_count() {
  file="$1"
  expected_count="$2"
  expected="$3"
  label="$4"
  actual="$(sed '/^[[:space:]]*#/d; s/^[[:space:]]*//' "$file" | grep -Fxc -- "$expected" || true)"
  [ "$actual" -eq "$expected_count" ] || fail "$file: $label must be $expected_count active command(s), found $actual"
}

assert_active_line() {
  assert_active_line_count "$1" 1 "$2" "$3"
}


assert_count 1 'name: validate \(ubuntu-latest\)'

# shellcheck disable=SC2016
assert_active_line "$workflow" \
  'SAME_REPOSITORY_PR: ${{ github.event_name == '\''pull_request'\'' && github.event.pull_request.head.repo.full_name == github.repository }}' \
  "same-repository PR provenance"

# A known-invalid queue candidate must not retain running/queued build slots.
# Author and maintenance runs still collect every shard's evidence. GitHub owns
# the matrix cancellation; the required aggregate must reject every non-success.
# shellcheck disable=SC2016
assert_active_line "$workflow" \
  'fail-fast: ${{ github.event_name == '\''merge_group'\'' }}' \
  "merge-queue fail-fast"
aggregate_script="$(awk '
  /^      - name: Require every validation group$/ { step = 1 }
  step && /^        run: \|$/ { body = 1; next }
  body && /^          / { sub(/^          /, ""); print; next }
  body && /[^[:space:]]/ { exit }
' "$workflow")"
[ -n "$aggregate_script" ] || fail "required aggregate script is missing"
for plan in success failure cancelled skipped; do
  for groups in success failure cancelled skipped; do
    result=0
    PLAN_RESULT="$plan" GROUPS_RESULT="$groups" bash -c "$aggregate_script" >/dev/null 2>&1 || result=$?
    if [ "$plan" = success ] && [ "$groups" = success ]; then
      [ "$result" -eq 0 ] || fail "required aggregate rejected successful validation"
    else
      [ "$result" -ne 0 ] || fail "required aggregate passed plan=$plan groups=$groups"
    fi
  done
done

# Execute the existing planner against its engine contract boundary. Defaults,
# opt-in, serial fallback and invalid configuration keep the same group set.
# Structural mutation fixtures re-enter this script; behavior needs one run,
# while the output-binding assertion below still applies to every fixture.
if [ "${TOUCHSTONE_CONTRACT_SELF_TEST:-0}" != 1 ]; then
(
  plan_fixture="$(mktemp -d)"
  trap 'rm -rf "$plan_fixture"' EXIT HUP INT TERM
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$PLANNED_CONTRACT"\n' >"$plan_fixture/touchstone-run.sh"
  step_script() {
    awk -v name="$1" '
    $0 == "      - name: " name { step = 1 }
    step && /^        run: \|$/ { body = 1; next }
    body && /^          / { sub(/^          /, ""); print; next }
    body && /[^[:space:]]/ { exit }
    ' "$workflow"
  }
  plan_script="$(step_script 'Plan validation groups')"
  [ -n "$plan_script" ] || fail "validation planner script is missing"
  grouped_contract='{"groups":[{"name":"checks"},{"name":"swift-a"},{"name":"swift-b"}]}'
  export SAME_REPOSITORY_PR=true
  check_plan() {
    event="$1" budget="$2" contract="$3" expected="$4" groups="$5"
    : >"$plan_fixture/outputs"
    EVENT_NAME="$event" VALIDATION_MAX_PARALLEL="$budget" PLANNED_CONTRACT="$contract" \
      RUNNER_TEMP="$plan_fixture" GITHUB_WORKSPACE="${PLAN_PROJECT:-$plan_fixture}" GITHUB_OUTPUT="$plan_fixture/outputs" \
      bash -c "$plan_script" || fail "planner rejected event=$event budget=$budget"
    grep -Fxq "max_parallel=$expected" "$plan_fixture/outputs" || fail "incorrect parallel budget for $event/$budget"
    matrix="$(sed -n 's/^matrix=//p' "$plan_fixture/outputs")"
    [ "$(printf '%s' "$matrix" | jq '.include | length')" = "$groups" ] || fail "planner changed the declared groups"
    if [ "$contract" = "$grouped_contract" ] && [ "$groups" = 3 ]; then
      printf '%s' "$matrix" | jq -e '[.include[].group] == ["checks","swift-a","swift-b"]' >/dev/null || fail "planner lost a declared group"
    elif [ "$groups" = 1 ]; then
      printf '%s' "$matrix" | jq -e '. == {include:[{name:"all",group:""}]}' >/dev/null || fail "planner lost its serial fallback"
    fi
  }
  check_plan pull_request '' "$grouped_contract" 2 3
  check_plan pull_request 1 "$grouped_contract" 1 3
  check_plan merge_group 3 "$grouped_contract" 3 3
  check_plan merge_group 999999999999999999999999 "$grouped_contract" 3 3
  check_plan pull_request 3 '{}' 1 1
  for event in workflow_call workflow_dispatch push; do check_plan "$event" 3 "$grouped_contract" 1 1; done
  check_targets() {
    targets="$(sed -n 's/^group_targets=//p' "$plan_fixture/outputs")"
    jq -e --argjson expected "$1" '. == $expected' <<<"$targets" >/dev/null || fail "unexpected runner targets: $targets"
  }
  LEGACY_TARGET=blacksmith check_plan pull_request 3 "$grouped_contract" 3 3
  check_targets '{"checks":"blacksmith","swift-a":"blacksmith","swift-b":"blacksmith"}'
  for legacy_target in local blacksmith; do
    for same_repository in false ''; do
      SAME_REPOSITORY_PR="$same_repository" LEGACY_TARGET="$legacy_target" check_plan pull_request 3 "$grouped_contract" 3 3
      check_targets '{"checks":"github","swift-a":"github","swift-b":"github"}'
    done
    (
      unset SAME_REPOSITORY_PR
      LEGACY_TARGET="$legacy_target" check_plan pull_request 3 "$grouped_contract" 3 3
      check_targets '{"checks":"github","swift-a":"github","swift-b":"github"}'
    )
    # Public same-repository PRs retain their established legacy placement.
    PRIVATE_PR=false LEGACY_TARGET="$legacy_target" check_plan pull_request 3 "$grouped_contract" 3 3
    check_targets "{\"checks\":\"$legacy_target\",\"swift-a\":\"$legacy_target\",\"swift-b\":\"$legacy_target\"}"
    SAME_REPOSITORY_PR=false LEGACY_TARGET="$legacy_target" check_plan merge_group 3 "$grouped_contract" 3 3
    check_targets "{\"checks\":\"$legacy_target\",\"swift-a\":\"$legacy_target\",\"swift-b\":\"$legacy_target\"}"
  done
  # A group named in LINUX_LOCAL_X64_GROUPS moves from the fleet to its
  # x86-64 runners; a group bound elsewhere keeps its target, and a malformed
  # list stops the plan instead of placing a group by accident.
  LINUX_LOCAL_X64_GROUPS='["swift-b"]' LEGACY_TARGET=local PRIVATE_PR=false check_plan merge_group 3 "$grouped_contract" 3 3
  check_targets '{"checks":"local","swift-a":"local","swift-b":"local-x64"}'
  LINUX_LOCAL_X64_GROUPS='["swift-b"]' LEGACY_TARGET=github check_plan merge_group 3 "$grouped_contract" 3 3
  check_targets '{"checks":"github","swift-a":"github","swift-b":"github"}'
  for malformed in '"swift-b"' '[3]' '["swift b"]' 'not JSON'; do
    : >"$plan_fixture/outputs"
    if LINUX_LOCAL_X64_GROUPS="$malformed" LEGACY_TARGET=local EVENT_NAME=merge_group VALIDATION_MAX_PARALLEL=3 \
      PLANNED_CONTRACT="$grouped_contract" RUNNER_TEMP="$plan_fixture" GITHUB_WORKSPACE="$plan_fixture" \
      GITHUB_OUTPUT="$plan_fixture/outputs" bash -c "$plan_script" >/dev/null 2>&1; then
      fail "planner accepted LINUX_LOCAL_X64_GROUPS=$malformed"
    fi
    ! grep -q '^group_targets=' "$plan_fixture/outputs" || fail "planner placed groups under LINUX_LOCAL_X64_GROUPS=$malformed"
  done
  export LINUX_LOCAL_PR_GROUPS='["checks","swift-a"]' PRIVATE_PR=true LOCAL_SEED=false LEGACY_TARGET=blacksmith
  check_plan pull_request 3 "$grouped_contract" 3 3
  check_targets '{"checks":"local","swift-a":"local","swift-b":"github"}'
  # Exercise the protected step with a current-run API stub. Only plausible
  # grants may read the API, and only a fully matched response admits a group.
  (
    overflow_script="$(step_script 'Verify GitHub overflow grant')"
    [ -n "$overflow_script" ] || fail "missing GitHub overflow grant verification"
    export GITHUB_API_URL=https://api.github.test GITHUB_REPOSITORY=o/r GITHUB_REPOSITORY_ID=37
    export GITHUB_RUN_NUMBER=19 GITHUB_RUN_ID=860 GH_TOKEN=fixture
    export GITHUB_OUTPUT="$plan_fixture/group" API_READS="$plan_fixture/reads"
    export MATRIX="$matrix" TARGETS="$targets"
    export PATH="$plan_fixture:$PATH"
    cat >"$plan_fixture/curl" <<'MOCK'
#!/usr/bin/env bash
echo read >>"$API_READS"
[[ "${!#}" == 'https://api.github.test/repos/o/r/actions/runs/860' ]] || exit 3
printf '%s\n' "$RUN_METADATA"
exit "${API_STATUS:-0}"
MOCK
    chmod +x "$plan_fixture/curl"
    valid="$(jq -nc '{v:1,repository_id:"37",workflow_id:42,run_number:19,event:"pull_request",group:"checks",expires_at:((now|floor)+360)}')"
    export GRANT="$valid"
    metadata='{"repository":{"id":37},"workflow_id":42,"id":860,"run_number":19,"run_attempt":1,"event":"pull_request","path":".github/workflows/validate.yml"}'
    export RUN_METADATA="$metadata"
    check_grant() {
      : >"$GITHUB_OUTPUT"; : >"$API_READS"
      bash -c "$overflow_script" >/dev/null || fail "grant verification interrupted validation"
      [ "$(cat "$GITHUB_OUTPUT")" = "$1" ] && [ "$(cat "$API_READS")" = "$2" ] \
        || fail "unexpected GitHub overflow result: $(cat "$GITHUB_OUTPUT") / $(cat "$API_READS")"
    }
    check_grant 'group=checks' read
    GRANT='invalid JSON' check_grant '' ''
    for change in '.v=2' '.repository_id="38"' '.run_number=20' '.event="merge_group"' \
      '.group="swift-b"' '.group="CHECKS"' '.expires_at=0' '.expires_at+=601' '.provider="paid"'; do
      GRANT="$(jq -c "$change" <<<"$valid")" check_grant '' ''
    done
    MATRIX="$(jq -c '.include += [{name:"CHECKS",group:"CHECKS"}]' <<<"$matrix")" check_grant '' ''
    for change in '.id=861' '.repository.id=38' '.workflow_id=43' '.run_number=20' \
      '.run_attempt=2' '.event="push"' '.path="other.yml"'; do
      RUN_METADATA="$(jq -c "$change" <<<"$metadata")" check_grant '' read
    done
    API_STATUS=22 check_grant '' read

    arm_script="$(step_script 'Select standard GitHub Arm for a qualified integration group')"
    [ -n "$arm_script" ] || fail "missing GitHub Arm group verification"
    check_arm() {
      : >"$GITHUB_OUTPUT"; : >"$API_READS"
      bash -c "$arm_script" >/dev/null || fail "Arm group selection interrupted validation"
      [ "$(cat "$GITHUB_OUTPUT")" = "$1" ] && [ "$(cat "$API_READS")" = "$2" ] || fail "unexpected Arm placement or API read"
    }
    export CONFIG='{"group":"swift-b","workflow_id":42}' GITHUB_SHA=abc
    arm_metadata='{"id":860,"repository":{"id":37},"workflow_id":42,"path":".github/workflows/validate.yml","event":"merge_group","head_sha":"abc","referenced_workflows":[]}'
    export RUN_METADATA="$arm_metadata"
    check_arm 'group=swift-b' read
    for bad in '{}' 'invalid' '{"group":"checks","workflow_id":42}' '{"group":"SWIFT-B","workflow_id":42}' '{"group":"swift-b","workflow_id":"42"}'; do
      CONFIG="$bad" check_arm '' ''
    done
    MATRIX="$(jq -c '.include += [{name:"SWIFT-B",group:"SWIFT-B"}]' <<<"$matrix")" check_arm '' ''
    for change in '.id=861' '.repository.id=38' '.workflow_id=43' '.path="other"' '.event="pull_request"' '.head_sha="other"' '.referenced_workflows=[{}]' 'del(.referenced_workflows)'; do
      RUN_METADATA="$(jq -c "$change" <<<"$arm_metadata")" check_arm '' read
    done
    API_STATUS=22 check_arm '' read
  )
  LINUX_LOCAL_PR_GROUPS='[]' check_plan pull_request 3 "$grouped_contract" 3 3
  check_targets '{"checks":"github","swift-a":"github","swift-b":"github"}'
  PRIVATE_PR=false check_plan pull_request 3 "$grouped_contract" 3 3
  check_targets '{"checks":"github","swift-a":"github","swift-b":"github"}'
  # The queue ignores the PR group list and keeps its legacy runner.
  for private_pr in true false; do
    PRIVATE_PR="$private_pr" check_plan merge_group 3 "$grouped_contract" 3 3
    check_targets '{"checks":"blacksmith","swift-a":"blacksmith","swift-b":"blacksmith"}'
  done
  check_plan pull_request 2 '{"groups":[{"name":"checks"},{"name":"CHECKS"}]}' 2 2
  jq -e 'length == 1 and (to_entries | all(.value == "github"))' <<<"$(sed -n 's/^group_targets=//p' "$plan_fixture/outputs")" >/dev/null || fail "case collision inherited a local target"
  check_plan pull_request 3 '{}' 1 1
  check_targets '{"all":"github"}'
  for local_seed in true false; do
    PRIVATE_PR=false LOCAL_SEED="$local_seed" check_plan workflow_dispatch 3 "$grouped_contract" 1 1
    if [ "$local_seed" = true ]; then check_targets '{"all":"local"}'; else check_targets '{"all":"blacksmith"}'; fi
  done
  for bad_groups in 'checks' '"checks"' '[""]' '[1]' '["*"]'; do
    : >"$plan_fixture/outputs"
    if EVENT_NAME=pull_request VALIDATION_MAX_PARALLEL=2 PLANNED_CONTRACT="$grouped_contract" \
      LINUX_LOCAL_PR_GROUPS="$bad_groups" RUNNER_TEMP="$plan_fixture" GITHUB_OUTPUT="$plan_fixture/outputs" \
      GITHUB_WORKSPACE="$plan_fixture" bash -c "$plan_script" >"$plan_fixture/diagnostic" 2>&1; then
      fail "planner accepted invalid local group list $bad_groups"
    fi
    [ ! -s "$plan_fixture/outputs" ] || fail "invalid local group list published a matrix"
  done
  unset LINUX_LOCAL_PR_GROUPS PRIVATE_PR LOCAL_SEED LEGACY_TARGET
  for budget in 0 -1 1.5 invalid; do
    : >"$plan_fixture/outputs"
    if EVENT_NAME=merge_group VALIDATION_MAX_PARALLEL="$budget" PLANNED_CONTRACT="$grouped_contract" \
      RUNNER_TEMP="$plan_fixture" GITHUB_WORKSPACE="$plan_fixture" GITHUB_OUTPUT="$plan_fixture/outputs" \
      bash -c "$plan_script" >"$plan_fixture/diagnostic" 2>&1; then fail "planner accepted invalid budget $budget"; fi
    [ ! -s "$plan_fixture/outputs" ] || fail "invalid budget published runnable matrix outputs"
    grep -q 'VALIDATION_MAX_PARALLEL' "$plan_fixture/diagnostic" || fail "invalid budget has no diagnostic"
  done

  # The validator owns eligibility; the planner admits its inventory only
  # when the exact regular declaration is already present in the trusted base.
  export PLAN_PROJECT="$plan_fixture/project"
  mkdir "$PLAN_PROJECT"
  git -C "$PLAN_PROJECT" init -q -b fixture
  git -C "$PLAN_PROJECT" config user.name fixture
  git -C "$PLAN_PROJECT" config user.email fixture@example.invalid
  fixture_tasks='[{"name":"checks"},{"name":"kits-journey"},{"name":"swift-a","merge_group":false},{"name":"swift-b","pull_request":false,"merge_group":false},{"name":"permit-db","pull_request":false,"merge_group":false},{"name":"checks-b"}]'
  eligibility_contract="$(jq -c '{schema:4,groups:map({name,tasks:[.name]}),pull_request_groups:map(select(.pull_request != false)|{name,tasks:[.name]}),merge_group_groups:map(select(.merge_group != false)|{name,tasks:[.name]})}' <<<"$fixture_tasks")"
  {
    printf '%s\n' 'schema = 4' '[validation]' 'runtime = "bash"' '[[validation.targets]]' 'name = "root"' 'path = "."'
    jq -r '.[] | "[[validation.tasks]]\nname = " + (.name|@json) + "\ntarget = \"root\"\ngroup = " + (.name|@json) + "\ncommand = \"touch candidate-ran\"\nrequired = true" + (if .pull_request == false then "\npull_request = false" else "" end) + (if .merge_group == false then "\nmerge_group = false" else "" end)' <<<"$fixture_tasks"
  } >"$PLAN_PROJECT/.touchstone.toml"
  git -C "$PLAN_PROJECT" add .touchstone.toml
  git -C "$PLAN_PROJECT" commit -qm base
  VALIDATION_BASE_SHA="$(git -C "$PLAN_PROJECT" rev-parse HEAD)"
  export VALIDATION_BASE_SHA
  git -C "$PLAN_PROJECT" commit --allow-empty -qm candidate
  trusted_candidate="$(git -C "$PLAN_PROJECT" rev-parse HEAD)"
  export GITHUB_SHA="$trusted_candidate"
  check_event() {
    grep -Fxq "validation_event=$1" "$plan_fixture/outputs" || fail "planner did not bind its execution event to $1"
  }
  check_plan pull_request 6 "$eligibility_contract" 4 4
  check_event pull_request
  SAME_REPOSITORY_PR=false LEGACY_TARGET=blacksmith check_plan pull_request 6 "$eligibility_contract" 4 4
  check_targets '{"checks":"github","kits-journey":"github","swift-a":"github","checks-b":"github"}'
  # A merge-queue candidate plans the groups its event keeps, under the same
  # provenance rule; a pull request's inventory never stands in for it.
  check_plan merge_group 6 "$eligibility_contract" 3 3
  check_event merge_group
  printf '%s' "$matrix" | jq -e '[.include[].group] == ["checks","kits-journey","checks-b"]' >/dev/null \
    || fail "planner did not keep exactly the merge group's groups"
  for event in schedule unknown; do
    check_plan "$event" 6 "$eligibility_contract" 6 6
    check_event ''
  done
  for change in 'del(.merge_group_groups)' '.merge_group_groups=[]' '.merge_group_groups=null' '.merge_group_groups="unknown"'; do
    check_plan merge_group 6 "$(jq -c "$change" <<<"$eligibility_contract")" 6 6
    check_event ''
  done
  for base in '' unknown 0000000000000000000000000000000000000000; do
    VALIDATION_BASE_SHA="$base" check_plan merge_group 6 "$eligibility_contract" 6 6
    check_event ''
  done
  for event in push workflow_dispatch workflow_call; do
    check_plan "$event" 6 "$eligibility_contract" 1 1
    check_event ''
  done
  for change in 'del(.pull_request_groups)' '.pull_request_groups=[]' '.pull_request_groups=null' '.pull_request_groups="unknown"'; do
    check_plan pull_request 6 "$(jq -c "$change" <<<"$eligibility_contract")" 6 6
    check_event ''
  done
  for base in '' unknown 0000000000000000000000000000000000000000; do
    VALIDATION_BASE_SHA="$base" check_plan pull_request 6 "$eligibility_contract" 6 6
    check_event ''
  done
  GITHUB_SHA="$VALIDATION_BASE_SHA" check_plan pull_request 6 "$eligibility_contract" 6 6
  check_event ''
  VALIDATION_BASE_SHA="$(git -C "$PLAN_PROJECT" rev-parse "HEAD^{tree}")" check_plan pull_request 6 "$eligibility_contract" 6 6
  check_event ''
  # Worktree-only changes must not borrow the unchanged Git blobs' authority.
  printf '\n# uncommitted change\n' >>"$PLAN_PROJECT/.touchstone.toml"
  check_plan pull_request 6 "$eligibility_contract" 6 6
  check_event ''
  git -C "$PLAN_PROJECT" add .touchstone.toml
  git -C "$PLAN_PROJECT" commit -qm changed-declaration
  GITHUB_SHA="$(git -C "$PLAN_PROJECT" rev-parse HEAD)" check_plan pull_request 6 "$eligibility_contract" 6 6
  check_event ''
  GITHUB_SHA="$(git -C "$PLAN_PROJECT" rev-parse HEAD)" check_plan merge_group 6 "$eligibility_contract" 6 6
  check_event ''
  git -C "$PLAN_PROJECT" reset --hard -q "$trusted_candidate"
  git -C "$PLAN_PROJECT" update-index --chmod=+x .touchstone.toml
  git -C "$PLAN_PROJECT" commit -qm changed-mode
  executable_base="$(git -C "$PLAN_PROJECT" rev-parse HEAD)"
  GITHUB_SHA="$executable_base" check_plan pull_request 6 "$eligibility_contract" 6 6
  check_event ''
  git -C "$PLAN_PROJECT" commit --allow-empty -qm matching-regular-executable
  VALIDATION_BASE_SHA="$executable_base" GITHUB_SHA="$(git -C "$PLAN_PROJECT" rev-parse HEAD)" check_plan pull_request 6 "$eligibility_contract" 4 4
  check_event pull_request
  git -C "$PLAN_PROJECT" reset --hard -q "$trusted_candidate"
  cp "$PLAN_PROJECT/.touchstone.toml" "$PLAN_PROJECT/declaration"
  rm "$PLAN_PROJECT/.touchstone.toml"
  ln -s declaration "$PLAN_PROJECT/.touchstone.toml"
  check_plan pull_request 6 "$eligibility_contract" 6 6
  check_event ''
  git -C "$PLAN_PROJECT" add .touchstone.toml declaration
  git -C "$PLAN_PROJECT" commit -qm symlink
  symlink_base="$(git -C "$PLAN_PROJECT" rev-parse HEAD)"
  git -C "$PLAN_PROJECT" commit --allow-empty -qm matching-symlink
  VALIDATION_BASE_SHA="$symlink_base" GITHUB_SHA="$(git -C "$PLAN_PROJECT" rev-parse HEAD)" check_plan pull_request 6 "$eligibility_contract" 6 6
  check_event ''
  git -C "$PLAN_PROJECT" reset --hard -q "$trusted_candidate"
  git -C "$PLAN_PROJECT" rm -q --cached .touchstone.toml
  git -C "$PLAN_PROJECT" commit -qm worktree-only-declaration
  missing_base="$(git -C "$PLAN_PROJECT" rev-parse HEAD)"
  git -C "$PLAN_PROJECT" commit --allow-empty -qm still-untracked
  VALIDATION_BASE_SHA="$missing_base" GITHUB_SHA="$(git -C "$PLAN_PROJECT" rev-parse HEAD)" check_plan pull_request 6 "$eligibility_contract" 6 6
  check_event ''
  [ ! -e "$PLAN_PROJECT/candidate-ran" ] || fail "planning executed candidate code"
)
fi
# shellcheck disable=SC2016
assert_active_line "$workflow" 'max-parallel: ${{ fromJSON(needs.plan.outputs.max_parallel) }}' 'planned parallel budget'
# shellcheck disable=SC2016
assert_active_line "$workflow" 'VALIDATION_BASE_SHA: ${{ github.event.pull_request.base.sha || github.event.merge_group.base_sha }}' 'trusted declaration base'
# shellcheck disable=SC2016
assert_active_line_count "$workflow" 2 'pull_request | merge_group) selection_args+=(--event "$VALIDATION_EVENT") ;;' 'preparation and execution pass the admitted event'
# shellcheck disable=SC2016
assert_active_line "$workflow" 'validation_event: ${{ steps.plan.outputs.validation_event }}' 'admitted event output'
# shellcheck disable=SC2016
assert_active_line_count "$workflow" 2 'VALIDATION_EVENT: ${{ needs.plan.outputs.validation_event }}' 'preparation and execution event binding'

# AUT-3412: candidate code never runs where a persistent host could keep what
# it leaves. The one self-hosted target is the linux-ephemeral fleet, whose
# runners take one job each in a fresh container, and only candidate
# execution may select it, through static per-event switches; every other job
# runs on GitHub-hosted Linux. The retired dynamic routing variables stay gone.
# shellcheck disable=SC2016
runner_selector='runs-on: ${{ needs.plan.outputs.local_merge_attempt == github.run_attempt && needs.plan.outputs.local_merge_group && needs.plan.outputs.local_merge_group == matrix.name && fromJSON(needs.plan.outputs.local_merge_labels) || github.run_attempt == 1 && needs.plan.outputs.github_overflow_group && needs.plan.outputs.github_overflow_group == matrix.name && '"'"'ubuntu-latest'"'"' || needs.plan.outputs.github_arm_group && needs.plan.outputs.github_arm_group == matrix.name && '"'"'ubuntu-24.04-arm'"'"' || fromJSON('"'"'{"local":["self-hosted","linux-ephemeral"],"local-x64":["self-hosted","linux-ephemeral","linux-x64"],"local-shared":["self-hosted","linux-ephemeral","linux-ephemeral-shared"],"local-x64-shared":["self-hosted","linux-ephemeral","linux-x64","linux-ephemeral-shared"],"blacksmith":"blacksmith-4vcpu-ubuntu-2404","github":"ubuntu-latest","blacksmith-shared":"blacksmith-4vcpu-ubuntu-2404","github-shared":"ubuntu-latest"}'"'"')[format('"'"'{0}{1}'"'"', fromJSON(needs.plan.outputs.group_targets)[matrix.name], github.event_name != '"'"'merge_group'"'"' && vars.LINUX_QUEUE_PRIORITY == '"'"'true'"'"' && '"'"'-shared'"'"' || '"'"''"'"')] }}'
# shellcheck disable=SC2016
active_count() {
  sed '/^[[:space:]]*#/d; s/^[[:space:]]*//' "$1" | grep -Fxc -- "$2" || true
}
for file in "$workflow" "$review_gate" "$delivery_evidence"; do
  for retired in LINUX_RUNNER LINUX_GATE_RUNNER; do
    if sed '/^[[:space:]]*#/d' "$file" | grep -q -- "$retired"; then
      fail "$file: no job may name '$retired'; dynamic Linux routing is retired (AUT-3412)"
    fi
  done
done
for gate in "$review_gate" "$delivery_evidence"; do
  if sed '/^[[:space:]]*#/d' "$gate" | grep -q -- self-hosted; then
    fail "$gate: no gate job runs on a self-hosted runner"
  fi
done
[ "$(sed '/^[[:space:]]*#/d' "$workflow" | grep -c -- self-hosted || true)" -eq 1 ] \
  && sed '/^[[:space:]]*#/d; s/^[[:space:]]*//' "$workflow" | grep -- self-hosted | grep -Fxq -- "$runner_selector" \
  || fail "$workflow: only the candidate runner selector may name self-hosted, and only the linux-ephemeral fleet"
# Counts alone cannot catch a plan/shard selector swap.
for job in plan validate-groups validate; do
  job_body="$(sed -n "/^  $job:/,/^  [a-z][a-z-]*:/p" "$workflow" | sed '$d')"
  expected_selector='runs-on: ubuntu-latest'
  [ "$job" != validate-groups ] || expected_selector="$runner_selector"
  [ "$job" != validate ] || expected_selector='runs-on: ubuntu-slim'
  [ "$(printf '%s\n' "$job_body" | sed '/^[[:space:]]*#/d; s/^[[:space:]]*//' | grep -Fxc -- "$expected_selector" || true)" -eq 1 ] \
    || fail "$workflow: $job must use its own runner selector"
done
for gate in "$review_gate" "$delivery_evidence"; do
  [ "$(active_count "$gate" 'runs-on: ubuntu-latest')" -eq 1 ] \
    || fail "$gate: its consumer job must run on GitHub-hosted ubuntu-latest"
done
# Self-test fixtures append jobs of their own; only production is exhaustive.
if [ "${TOUCHSTONE_CONTRACT_SELF_TEST:-0}" != 1 ]; then
  [ "$(active_count "$workflow" "$runner_selector")" -eq 1 ] \
    || fail "$workflow: only candidate execution picks a cloud"
  assert_active_line <(sed -n '/^  source-contract:/,/^  plan:/p' "$workflow") \
    'runs-on: ubuntu-24.04' 'source contract runner with atomic mkdir'
  [ "$(grep -Ec '^[[:space:]]*runs-on:' "$workflow" || true)" -eq 4 ] \
    || fail "$workflow: expected four runner declarations"
  for gate in "$review_gate" "$delivery_evidence"; do
    [ "$(grep -Ec '^[[:space:]]*runs-on:' "$gate" || true)" -eq 1 ] \
      || fail "$gate: a job runs somewhere other than GitHub-hosted ubuntu-latest"
  done
fi
# Bind each fixture flag to the corresponding GitHub trust boundary.
# shellcheck disable=SC2016
assert_active_line "$workflow" 'group_targets: ${{ steps.plan.outputs.group_targets }}' 'planned group targets'
assert_active_line "$workflow" 'github_overflow_group: ${{ steps.overflow.outputs.group }}' 'verified GitHub group'
assert_active_line "$workflow" 'github_arm_group: ${{ steps.arm.outputs.group }}' 'qualified GitHub Arm group'
# shellcheck disable=SC2016
assert_active_line "$workflow" 'local_merge_group: ${{ steps.local-merge.outputs.group }}' 'admitted local merge group'
# shellcheck disable=SC2016
assert_active_line "$workflow" 'local_merge_labels: ${{ steps.local-merge.outputs.labels }}' 'admitted single-use selector'
# shellcheck disable=SC2016
assert_active_line "$workflow" 'local_merge_attempt: ${{ steps.local-merge.outputs.attempt }}' 'admitted attempt binding'
assert_active_line "$workflow" "if: github.event_name == 'merge_group' && github.event.repository.private && github.event.merge_group.base_ref == format('refs/heads/{0}', github.event.repository.default_branch)" 'private default-branch local merge intake'
# shellcheck disable=SC2016
assert_active_line "$workflow" 'python3 "$helper" plan' 'pinned local merge planner'
# The helper carries committed routing policy. Every reviewed revision must
# bind the bytes actually exercised by the source contract, including policy.
routing_checksum="$(sed -n 's/^[[:space:]]*routing_sha256="\([0-9a-f]*\)"$/\1/p' "$workflow")"
[ "${#routing_checksum}" -eq 64 ] || fail 'local merge helper checksum is missing or ambiguous'
if [ "${TOUCHSTONE_CONTRACT_SELF_TEST:-0}" != 1 ]; then
  actual_routing_checksum="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$repo_root/runner/merge-routing.py")"
  [ "$routing_checksum" = "$actual_routing_checksum" ] || fail 'local merge helper differs from its protected pin'
fi
# shellcheck disable=SC2016
assert_active_line "$workflow" 'printf '\''%s  %s\n'\'' "$routing_sha256" "$helper" | sha256sum --check --strict' 'local merge helper integrity check'
assert_active_line "$workflow" "if: github.event_name == 'merge_group' && github.event.repository.private && github.event.merge_group.base_ref == format('refs/heads/{0}', github.event.repository.default_branch) && vars.LINUX_QUEUE_ARM_GROUP != ''" 'private default-branch Arm integration'
assert_active_line "$workflow" "if: github.run_attempt == 1 && github.event_name == 'pull_request' && github.event.repository.private && github.event.pull_request.head.repo.full_name == github.repository && vars.LINUX_LOCAL_PR_GROUPS != '' && vars.LINUX_GITHUB_OVERFLOW != ''" 'first-attempt private same-repository overflow'
assert_active_line "$workflow" 'GRANT: ${{ vars.LINUX_GITHUB_OVERFLOW }}' 'trusted GitHub overflow configuration'
assert_active_line "$workflow" "PRIVATE_PR: \${{ github.event_name == 'pull_request' && github.event.repository.private && github.event.pull_request.head.repo.full_name == github.repository }}" 'private same-repository PR'
assert_active_line "$workflow" "LOCAL_SEED: \${{ (github.event_name == 'push' || github.event_name == 'workflow_dispatch') && github.event.repository.private && github.ref == format('refs/heads/{0}', github.event.repository.default_branch) && inputs.runner == 'local' && !inputs.blacksmith }}" 'private default-branch local seed'
assert_active_line "$workflow" "LEGACY_TARGET: \${{ inputs.blacksmith && 'blacksmith' || inputs.runner || (github.event_name == 'merge_group' && vars.LINUX_QUEUE_RUNNER) || (github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name == github.repository && vars.LINUX_PR_RUNNER) || vars.LINUX_VALIDATION_RUNNER || (vars.BLACKSMITH_LINUX == 'true' && 'blacksmith') || 'github' }}" 'legacy runner precedence'
assert_active_line "$workflow" 'LINUX_LOCAL_PR_GROUPS: ${{ vars.LINUX_LOCAL_PR_GROUPS }}' 'trusted group configuration'
# AUT-2851: explicit caller opt-in wins. The input stays false by default.
# AUT-3412: LINUX_VALIDATION_RUNNER names the cloud and wins over
# BLACKSMITH_LINUX; LINUX_PR_RUNNER and LINUX_QUEUE_RUNNER override it per
# event and may also name the local fleet. Planning refuses any other value, so
# a misspelling cannot fall through to another runner unnoticed.
plan_body="$(sed -n '/^  plan:/,/^  validate-groups:/p' "$workflow")"
printf '%s\n' "$plan_body" | grep -Fxq '          LINUX_VALIDATION_RUNNER: ${{ vars.LINUX_VALIDATION_RUNNER }}' \
  || fail "planning must read LINUX_VALIDATION_RUNNER to check it"
guard="$(printf '%s\n' "$plan_body" | sed -n '/A misspelt runner/,/^          done$/p' | sed 's/^          //')"
[ -n "$guard" ] || fail "planning must carry the runner switch guard"
printf '%s\n' "$plan_body" | grep -Fxq '          INPUT_RUNNER: ${{ inputs.runner }}' \
  || fail "planning must read the runner input to check it"
for switch in LINUX_PR_RUNNER LINUX_QUEUE_RUNNER INPUT_RUNNER; do
  [ "$switch" = INPUT_RUNNER ] || printf '%s\n' "$plan_body" | grep -Fxq "          $switch: \${{ vars.$switch }}" \
    || fail "planning must read $switch to check it"
  for value in '' local blacksmith github; do
    env "$switch=$value" bash -c "set -euo pipefail; $guard" >/dev/null 2>&1 \
      || fail "planning refuses $switch='$value'"
  done
  for value in Local linux-ephemeral self-hosted ' local'; do
    if env "$switch=$value" bash -c "set -euo pipefail; $guard" >/dev/null 2>&1; then
      fail "planning accepts $switch='$value'"
    fi
  done
done
for value in '' blacksmith github; do
  LINUX_VALIDATION_RUNNER="$value" bash -c "set -euo pipefail; $guard" >/dev/null 2>&1 \
    || fail "planning refuses LINUX_VALIDATION_RUNNER='$value'"
done
for value in Blacksmith local linux-ephemeral ' github'; do
  if LINUX_VALIDATION_RUNNER="$value" bash -c "set -euo pipefail; $guard" >/dev/null 2>&1; then
    fail "planning accepts LINUX_VALIDATION_RUNNER='$value'"
  fi
done
assert_active_line "$workflow" 'blacksmith:' "Blacksmith trial input"
blacksmith_input="$(sed -n '/^      blacksmith:/,/^  pull_request:/p' "$workflow")"
printf '%s\n' "$blacksmith_input" | grep -Fxq '        type: boolean' \
  || fail "Blacksmith trial must be a boolean input"
printf '%s\n' "$blacksmith_input" | grep -Fxq '        default: false' \
  || fail "Blacksmith trial must remain opt-in"
# AUT-2821: only Swift-cache consumers get a cold-build allowance. Non-Swift
# validation retains 30 minutes; explicit seed input wins.
# shellcheck disable=SC2016
assert_active_line "$workflow" \
  "timeout-minutes: \${{ inputs.timeout_minutes || (vars.SWIFT_BUILD_CACHE == 'true' && 60 || 30) }}" \
  "validate job timeout"
assert_active_line "$workflow" 'timeout_minutes:' "validate timeout input"
[ "$(sed -n '/^  workflow_call:/,/^  pull_request:/p' "$workflow" | grep -c '^        default: 30$')" -eq 1 ] \
  || fail "$workflow: the timeout input must default to the pull-request limit"
# The plan job and the shard job each fetch the pinned engine and invoke
# it against the candidate: the plan to read its groups, each shard to run
# one group. The source-contract job fetches its own copy by contract.
assert_count 3 'uses: actions/checkout@[0-9a-f]{40}'
# Preserve full history; only candidate execution may opt out of eagerly
# transferring historical blobs. The other checkout owners remain unchanged.
ruby -rpsych - "$workflow" <<'RUBY'
document = Psych.parse_file(ARGV.fetch(0)).to_ruby
# Bind the actual group template to the caller contexts used by cache runs.
# The old template resolves the opted-in schedule to the same key as a seed.
group = document.fetch('concurrency').fetch('group')
main = 'refs/heads/main'
queue = 'refs/heads/gh-readonly-queue/main/pr-17-candidate'
[
  ['schedule', true, main, nil, "schedule-#{main}"],
  ['schedule', false, main, nil, main],
  ['schedule', nil, main, nil, main],
  ['push', true, main, nil, main],
  ['workflow_dispatch', true, main, nil, main],
  ['pull_request', true, 'refs/pull/17/merge', '17', '17'],
  ['merge_group', true, queue, nil, queue],
].each do |event, opted_in, ref, number, expected|
  substitutions = {
    '${{ github.repository }}' => 'autumngarage/hesperus',
    '${{ github.event.pull_request.number || github.ref }}' => number || ref,
    "${{ inputs.separate_scheduled_validation && github.event_name == 'schedule' && 'schedule-' || '' }}" =>
      opted_in && event == 'schedule' ? 'schedule-' : '',
  }
  resolved = group.gsub(/\$\{\{ [^}]+ \}\}/) { |part| substitutions.fetch(part) }
  raise "unexpected validation group for #{event}/#{opted_in.inspect}: #{resolved}" unless resolved == "validate-autumngarage/hesperus-#{expected}"
end
inputs = (document['on'] || document.fetch(true)).fetch('workflow_call').fetch('inputs')
%w[separate_scheduled_validation force_full_checkout].each do |name|
  option = inputs.fetch(name)
  raise "#{name} must be a default-off boolean" unless option['type'] == 'boolean' && option['default'] == false
end
checkouts = []
document.fetch('jobs').each do |job_name, job|
  (job['steps'] || []).each do |step|
    checkouts << [job_name, step] if step.fetch('uses', '').start_with?('actions/checkout@')
  end
end
candidate = checkouts.select { |job, step| job == 'validate-groups' && step['name'] == 'Checkout target repository' }
raise 'candidate checkout must be unique' unless candidate.length == 1
settings = candidate.first.last.fetch('with')
expected = "${{ inputs.force_full_checkout != true && vars.VALIDATION_BLOBLESS_CHECKOUT == 'true' && 'blob:none' || '' }}"
raise 'candidate checkout must retain full history' unless settings['fetch-depth'] == 0
raise 'candidate checkout must honor full-checkout override and the existing blobless opt-in' unless settings['filter'] == expected
checkouts.each do |job, step|
  next if job == 'validate-groups' && step['name'] == 'Checkout target repository'
  raise 'only candidate checkout may configure a filter' if step.fetch('with', {}).key?('filter')
end
RUBY

# Exercise Git's real protocol once, not for each recursive structural fixture.
# Mirror checkout's init/fetch-all-refspecs/checkout sequence, including a merge.
if [ "${TOUCHSTONE_CONTRACT_SELF_TEST:-0}" != 1 ]; then
(
  history_fixture="$(mktemp -d)"
  trap 'rm -rf "$history_fixture"' EXIT HUP INT TERM
  seed="$history_fixture/seed"
  git init -q -b main "$seed"
  git -C "$seed" config user.email fixture@example.invalid
  git -C "$seed" config user.name fixture
  git -C "$seed" config uploadpack.allowFilter true
  python3 - "$seed/old.bin" <<'PY'
import random, sys
from pathlib import Path
Path(sys.argv[1]).write_bytes(random.Random(0).randbytes(16384))
PY
  cp "$seed/old.bin" "$history_fixture/old.bin"
  printf 'base\n' >"$seed/README"
  git -C "$seed" add README old.bin
  git -C "$seed" commit -qm initial
  old_commit="$(git -C "$seed" rev-parse HEAD)"
  old_blob="$(git -C "$seed" rev-parse HEAD:old.bin)"
  git -C "$seed" rm -q old.bin
  git -C "$seed" commit -qm remove-old-file
  base="$(git -C "$seed" rev-parse HEAD)"
  git -C "$seed" tag fixture-base "$base"
  git -C "$seed" checkout -qb feature
  printf 'feature\n' >"$seed/feature.txt"
  git -C "$seed" add feature.txt
  git -C "$seed" commit -qm feature
  feature="$(git -C "$seed" rev-parse HEAD)"
  git -C "$seed" checkout -q main
  printf 'main\n' >"$seed/main.txt"
  git -C "$seed" add main.txt
  git -C "$seed" commit -qm main
  main="$(git -C "$seed" rev-parse HEAD)"
  queue_ref="gh-readonly-queue/main/pr-7-$base"
  git -C "$seed" checkout -qb "$queue_ref"
  git -C "$seed" merge -q --no-ff feature -m candidate
  candidate="$(git -C "$seed" rev-parse HEAD)"
  git -C "$seed" archive "$candidate" >"$history_fixture/expected.tar"
  git -C "$seed" diff --name-only --no-renames "$base" "$candidate" >"$history_fixture/expected-paths"
  for filter in full blobless; do
    checkout="$history_fixture/$filter"
    git init -q "$checkout"
    git -C "$checkout" remote add origin "file://$seed"
    # File transport is this fixture's stand-in for authenticated GitHub HTTPS.
    git -C "$checkout" config protocol.file.allow always
    options=()
    [ "$filter" != blobless ] || options=(--filter=blob:none)
    git -C "$checkout" -c protocol.version=2 fetch -q --no-tags --prune --no-recurse-submodules \
      ${options[@]+"${options[@]}"} origin '+refs/heads/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*'
    git -C "$checkout" checkout -q -B "$queue_ref" "refs/remotes/origin/$queue_ref"
    [ "$(git -C "$checkout" rev-parse HEAD)" = "$candidate" ] || fail 'checkout changed candidate identity'
    [ "$(git -C "$checkout" rev-parse 'HEAD^{tree}')" = "$(git -C "$seed" rev-parse 'HEAD^{tree}')" ] || fail 'checkout changed candidate tree'
    [ "$(git -C "$checkout" rev-parse HEAD^1)" = "$main" ] || fail 'checkout lost first parent'
    [ "$(git -C "$checkout" rev-parse HEAD^2)" = "$feature" ] || fail 'checkout lost second parent'
    [ "$(git -C "$checkout" merge-base HEAD^1 HEAD^2)" = "$base" ] || fail 'checkout lost merge base'
    [ "$(git -C "$checkout" rev-parse refs/tags/fixture-base)" = "$base" ] || fail 'checkout lost tag'
    [ "$(git -C "$checkout" rev-parse --is-shallow-repository)" = false ] || fail 'checkout became shallow'
    [ -z "$(git -C "$checkout" status --porcelain)" ] || fail 'checkout worktree differs'
    git -C "$checkout" diff --name-only --no-renames "$base" HEAD >"$history_fixture/paths"
    cmp "$history_fixture/paths" "$history_fixture/expected-paths" || fail 'checkout changed path selection'
    git -C "$checkout" archive HEAD >"$history_fixture/actual.tar"
    cmp "$history_fixture/expected.tar" "$history_fixture/actual.tar" || fail 'checkout changed current archive'
    git -C "$checkout" rev-list --objects --all --missing=print >"$history_fixture/objects"
    if [ "$filter" = blobless ]; then
      grep -Fxq "?$old_blob" "$history_fixture/objects" || fail 'unused historical blob was transferred eagerly'
      git -C "$checkout" remote set-url origin "file://$history_fixture/disconnected"
      if git -C "$checkout" show "$old_commit:old.bin" >"$history_fixture/absent" 2>"$history_fixture/disconnected.log"; then
        fail 'a disconnected historical read silently succeeded'
      fi
      git -C "$checkout" remote set-url origin "file://$seed"
    else
      if grep -Fxq "?$old_blob" "$history_fixture/objects"; then fail 'default checkout lost historical blob'; fi
    fi
    git -C "$checkout" show "$old_commit:old.bin" >"$history_fixture/returned.bin"
    cmp "$history_fixture/old.bin" "$history_fixture/returned.bin" || fail 'historical read changed bytes'
  done
)
fi
assert_count 2 'touchstone_revision="[0-9a-f]{40}"'
assert_count 3 'touchstone_sha256="[0-9a-f]{64}"'
assert_count 3 'raw\.githubusercontent\.com/autumngarage/touchstone/'
assert_count 5 'sha256sum --check --strict'
assert_count 2 'touchstone-run\.sh" validate'
assert_count 1 'touchstone-run\.sh" prepare'
# The workflow must pass the runner-provided variable literally.
# shellcheck disable=SC2016
assert_count 3 '--project "\$GITHUB_WORKSPACE"'
assert_count 3 '--json'
# The merge queue tests a temporary merge commit; a required check that does
# not report there ejects every queue entry.
assert_count 1 '^  merge_group:'
assert_count 1 'types: \[checks_requested\]'

if [ "${TOUCHSTONE_CONTRACT_SELF_TEST:-0}" != 1 ]; then
  PYTHONDONTWRITEBYTECODE=1 python3 "$repo_root/tests/test-merge-routing.py"
  PYTHONDONTWRITEBYTECODE=1 python3 "$repo_root/tests/test-kvm-admission.py"
  PYTHONDONTWRITEBYTECODE=1 python3 "$repo_root/tests/test-status-credential.py"
  npm ci --prefix "$repo_root/runner/status-issuer" --ignore-scripts --no-audit --no-fund
  npm test --prefix "$repo_root/runner/status-issuer"
  python3 "$repo_root/tests/test-swift-cache.py"
  python3 "$repo_root/tests/test-rust-cache.py"
fi

if grep -Eq 'tests/test-\*\.sh|(^|[^[:alnum:]_-])(npm|pip|uv|brew|apt-get)([^[:alnum:]_-]|$)' "$workflow"; then
  fail "required workflow must invoke only the declaration engine"
fi

if grep -Eq 'TOUCHSTONE_(REVISION|SHA256)_PLACEHOLDER' "$workflow"; then
  fail "validator revision and checksum must be pinned before commit"
fi

# Required gates: pinned evaluator fetches with checksums, both PR and queue
# events, read-only tokens, no checkout of target code, no publication.
for gate in "$review_gate" "$delivery_evidence"; do
  grep -q 'sha256sum --check --strict' "$gate" || fail "$gate: checksum is not enforced"
  grep -q '^  merge_group:' "$gate" || fail "$gate: does not run on merge_group"
  grep -q '^  pull_request:' "$gate" || fail "$gate: does not run on pull_request"
  grep -q 'gh-readonly-queue' "$gate" || fail "$gate: cannot name the pull request behind a queue commit"
  if grep -Eq 'checks: write|statuses: write|contents: write' "$gate"; then fail "$gate: a required gate must not hold write permissions"; fi
  if grep -Eq 'uses: actions/checkout' "$gate" && ! grep -q "github.repository == 'autumngarage/touchstone-workflows'" "$gate"; then fail "$gate: checks out target code"; fi
done
grep -Eq 'touchstone_revision="[0-9a-f]{40}"' "$review_gate" || fail "$review_gate: evaluator revision is not pinned"
grep -Eq 'evaluator_sha256="[0-9a-f]{64}"' "$review_gate" || fail "$review_gate: evaluator checksum is not pinned"
bash "$(dirname "${BASH_SOURCE[0]}")/test-evidence-pin.sh"
for gate in "$review_gate" "$delivery_evidence"; do grep -q "PLACEHOLDER" "$gate" && fail "$gate: evaluator pins are placeholders"; done

# Behavior v1 binds each immutable fetch to the variable it pins and to an
# executed checksum command. Retaining those strings in comments or unused
# assignments is not evidence that the workflow enforces them.
# shellcheck disable=SC1003,SC2016
# The plan job and the shard job each fetch and verify the pinned engine.
assert_active_line_count "$workflow" 2 \
  '"https://raw.githubusercontent.com/autumngarage/touchstone/${touchstone_revision}/scripts/touchstone-run.sh" \' \
  "validator fetch"
assert_active_line_count "$workflow" 3 \
  "printf '%s  %s\\n' \"\$touchstone_sha256\" \"\$validator\" | sha256sum --check --strict" \
  "validator checksum"
# The source manifest owns engine compatibility. The consumer workflow keeps
# the immutable values inline because required workflows execute in a target
# checkout, while this test makes drift between the two declarations fatal.
jq -e '
  .validationEngine.contractVersion == 1
  and (.validationEngine | keys == ["contractVersion", "path", "repository", "revision", "sha256", "supportedProjectSchemas"])
  and .validationEngine.repository == "autumngarage/touchstone"
  and .validationEngine.path == "scripts/touchstone-run.sh"
  and (.validationEngine.revision | test("^[0-9a-f]{40}$"))
  and (.validationEngine.sha256 | test("^[0-9a-f]{64}$"))
  and .validationEngine.supportedProjectSchemas == [1, 2, 3, 4]
' "$source_contract" >/dev/null || fail "$source_contract: invalid validation-engine contract"
manifest_engine_revision="$(jq -r '.validationEngine.revision' "$source_contract")"
manifest_engine_sha256="$(jq -r '.validationEngine.sha256' "$source_contract")"
# Fetches and the post-preparation execution check bind the same engine;
# collapsing identical pins makes drift at any boundary fatal.
workflow_engine_revision="$(sed -n 's/^[[:space:]]*touchstone_revision="\([0-9a-f][0-9a-f]*\)"$/\1/p' "$workflow" | sort -u)"
workflow_engine_sha256="$(sed -n 's/^[[:space:]]*touchstone_sha256="\([0-9a-f][0-9a-f]*\)"$/\1/p' "$workflow" | sort -u)"
[ "$workflow_engine_revision" = "$manifest_engine_revision" ] \
  || fail "$workflow: validator revision differs from $source_contract"
[ "$workflow_engine_sha256" = "$manifest_engine_sha256" ] \
  || fail "$workflow: validator checksum differs from $source_contract"
# shellcheck disable=SC1003,SC2016
assert_active_line "$workflow" \
  '"https://raw.githubusercontent.com/autumngarage/touchstone/${engine_revision}/${engine_path}" \' \
  "source-contract validator fetch"
assert_active_line "$workflow" \
  "printf '%s  %s\\n' \"\$engine_sha256\" \"\$validator\" | sha256sum --check --strict" \
  "source-contract validator checksum"
assert_active_line "$workflow" \
  "printf 'TOUCHSTONE_ENGINE_PATH=%s\\n' \"\$validator\" >>\"\$GITHUB_ENV\"" \
  "source-contract validator handoff"

if [ -n "${TOUCHSTONE_ENGINE_PATH:-}" ] && [ "${TOUCHSTONE_CONTRACT_SELF_TEST:-0}" != 1 ]; then
  [ -f "$TOUCHSTONE_ENGINE_PATH" ] || fail "declared validation engine is missing: $TOUCHSTONE_ENGINE_PATH"
  if command -v sha256sum >/dev/null 2>&1; then
    actual_engine_sha256="$(sha256sum "$TOUCHSTONE_ENGINE_PATH" | awk '{print $1}')"
  else
    actual_engine_sha256="$(shasum -a 256 "$TOUCHSTONE_ENGINE_PATH" | awk '{print $1}')"
  fi
  [ "$actual_engine_sha256" = "$manifest_engine_sha256" ] \
    || fail "declared validation engine checksum differs from $source_contract"

  engine_fixture="$(mktemp -d)"
  for schema in 1 2 3 4; do
    project="$engine_fixture/schema-$schema"
    mkdir -p "$project"
    printf '%s\n' \
      "schema = $schema" \
      '' \
      '[validation]' \
      'runtime = "bash"' \
      'setup = "touch setup-ran"' \
      '' \
      '[[validation.targets]]' \
      'name = "root"' \
      'path = "."' \
      '' \
      '[[validation.tasks]]' \
      'name = "contract"' \
      'target = "root"' \
      'command = "true"' \
      'required = true' >"$project/.touchstone.toml"
    if [ "$schema" -eq 4 ]; then
      printf '%s\n' 'pull_request = true' >>"$project/.touchstone.toml"
    fi
    if [ "$schema" -eq 2 ]; then
      printf '%s\n' \
        '' \
        '[[validation.tasks]]' \
        'name = "authoring-guard"' \
        'target = "root"' \
        'stage = "commit"' \
        'command = "true"' \
        'required = true' >>"$project/.touchstone.toml"
    fi
    bash "$TOUCHSTONE_ENGINE_PATH" validate --project "$project" --check-contract --json >"$project/result.json" \
      || fail "declared validation engine rejected project schema $schema"
    jq -e --argjson schema "$schema" '.schema == $schema and .verdict == "valid"' "$project/result.json" >/dev/null \
      || fail "declared validation engine reported the wrong result for project schema $schema"
    bash "$TOUCHSTONE_ENGINE_PATH" prepare --project "$project" --json >"$project/preparation.json" \
      || fail "declared validation engine failed to prepare project schema $schema"
    jq -e '.verdict == "prepared" and .ran == 0 and .failed == 0' "$project/preparation.json" >/dev/null \
      || fail "preparation claimed validation for schema $schema"
    [ -f "$project/setup-ran" ] || fail "preparation skipped declared setup"
    bash "$TOUCHSTONE_ENGINE_PATH" validate --project "$project" --json >"$project/execution.json" \
      || fail "declared validation engine failed project schema $schema through the production path"
    jq -e '.verdict == "passed" and .ran == 1 and .skipped == 0 and .failed == 0' "$project/execution.json" >/dev/null \
      || fail "declared validation engine reported the wrong production result for project schema $schema"
  done
  rm -rf "$engine_fixture"
  echo "  OK: declared validation engine prepares and validates project schemas 1-4"
fi
# shellcheck disable=SC1003,SC2016
assert_active_line "$review_gate" \
  '"https://raw.githubusercontent.com/autumngarage/touchstone/${touchstone_revision}/.github/review-gate/evaluate-v3.jq" \' \
  "review evaluator fetch"
# shellcheck disable=SC2016
assert_active_line "$review_gate" \
  'echo "${evaluator_sha256}  $RUNNER_TEMP/evaluate-v3.jq" | sha256sum --check --strict' \
  "review evaluator checksum"
assert_active_line "$review_gate" \
  'timeout-minutes: 20' \
  "review job timeout"
assert_active_line "$review_gate" \
  'REVIEW_EVIDENCE_WAIT_SECONDS: 600' \
  "review evidence deadline"
assert_active_line "$review_gate" \
  'REST_REQUEST_LIMIT: 16' \
  "review REST request bound"
assert_active_line "$review_gate" \
  'MAX_EVIDENCE_PAGES: 4' \
  "review evidence page bound"
assert_active_line "$review_gate" \
  'group: review-gate-${{ github.repository }}-${{ github.event.pull_request.number || github.ref }}' \
  "review run concurrency identity"
assert_active_line "$review_gate" \
  'cancel-in-progress: ${{ github.event_name == '\''pull_request'\'' }}' \
  "pull-request review run replacement"
# AUT-1591: a newer push supersedes the older head's validation and evidence
# runs too, and a merge-queue run is never cancelled. Each workflow keeps its
# own group so one cannot cancel another's run.
assert_active_line "$workflow" \
  'cancel-in-progress: ${{ github.event_name == '\''pull_request'\'' }}' \
  "pull-request validation run replacement"
assert_active_line "$delivery_evidence" \
  'group: delivery-evidence-${{ github.repository }}-${{ github.event.pull_request.number || github.ref }}' \
  "delivery-evidence run concurrency identity"
assert_active_line "$delivery_evidence" \
  'cancel-in-progress: ${{ github.event_name == '\''pull_request'\'' }}' \
  "pull-request delivery-evidence run replacement"
assert_active_line "$review_gate" \
  'decide_review_gate' \
  "production one-shot evaluation"
# Behavior v3 evaluates only current GitHub surfaces: the evidence document,
# the bounded resolver, and the pinned evaluator must each be one active
# command, and no prior-snapshot machinery may reappear. Under behavior
# contract 4 the evidence document stays the pinned evaluator's version-3
# input: the evaluator refuses any other version, and contract 4 changes only
# what the workflow does with the verdict.
assert_active_line "$review_gate" \
  'gateBehaviorContractVersion: 3, complete: true,' \
  "evaluator evidence contract version"
assert_active_line "$review_gate" \
  'resolve_head_prefix_candidates "$head" "$tmp/issues.json" "$tmp/issues-resolved.json"' \
  "bounded head-prefix resolution"
assert_active_line "$review_gate" \
  'jq -f "$RUNNER_TEMP/evaluate-v3.jq" "$tmp/evidence.json" >"$tmp/verdict.json"' \
  "pinned evaluator execution"
if grep -Eq 'priorIssueComments|priorReviewComments|evidenceCutoffAt|fixCommitReachability|authorPermissions' "$review_gate"; then
  fail "$review_gate: historical reconstruction machinery reappeared in behavior v3"
fi
# shellcheck disable=SC1003,SC2016
assert_active_line "$delivery_evidence" \
  '"https://raw.githubusercontent.com/autumngarage/touchstone/${touchstone_revision}/scripts/check-delivery-evidence.sh" \' \
  "delivery evaluator fetch"
# shellcheck disable=SC2016
assert_active_line "$delivery_evidence" \
  'echo "${evaluator_sha256}  $RUNNER_TEMP/check-delivery-evidence.sh" | sha256sum --check --strict' \
  "delivery evaluator checksum"
# shellcheck disable=SC2016
assert_active_line "$review_gate" \
  'fetch_pull_request "$event_mode" "$number" "$event_head" "$event_base_ref" "$tmp/pr.json"' \
  "production coordinate validation"

echo "==> behavior-v2 workflows share refresh triggers and use read-only permissions"
for gate in "$workflow" "$review_gate" "$delivery_evidence"; do
  ruby -rpsych -e '
    pairs = lambda do |node, label|
      raise "#{label} must be a mapping" unless node.is_a?(Psych::Nodes::Mapping)
      node.children.each_slice(2).to_a
    end
    scalar = lambda do |node, label|
      raise "#{label} must be a scalar" unless node.is_a?(Psych::Nodes::Scalar)
      node.value
    end
    one = lambda do |entries, name, label|
      matches = entries.select { |key, _| scalar.call(key, label) == name }
      raise "#{label} must declare #{name} exactly once" unless matches.length == 1
      matches.first.fetch(1)
    end

    root = pairs.call(Psych.parse_file(ARGV.fetch(0)).root, "workflow")
    triggers = pairs.call(one.call(root, "on", "workflow"), "on")
    pull_request = one.call(triggers, "pull_request", "on")
    fields = pairs.call(pull_request, "pull_request")
    raise "pull_request must declare only types" unless fields.length == 1
    types = one.call(fields, "types", "pull_request")
    raise "pull_request types must be a sequence" unless types.is_a?(Psych::Nodes::Sequence)
    actual = types.children.map { |node| scalar.call(node, "pull_request type") }.sort
    required = %w[edited opened ready_for_review reopened synchronize]
    raise "pull_request types must cover #{required.join(", ")}" unless actual == required

    merge_group = pairs.call(one.call(triggers, "merge_group", "on"), "merge_group")
    raise "merge_group must declare only types" unless merge_group.length == 1
    merge_types = one.call(merge_group, "types", "merge_group")
    raise "merge_group types must be a sequence" unless merge_types.is_a?(Psych::Nodes::Sequence)
    actual_merge_types = merge_types.children.map { |node| scalar.call(node, "merge_group type") }
    raise "merge_group types must be checks_requested" unless actual_merge_types == ["checks_requested"]

    permissions = pairs.call(one.call(root, "permissions", "workflow"), "permissions")
    raise "permissions must not be empty" if permissions.empty?
    declared_permissions = []
    permissions.each do |key, value|
      name = scalar.call(key, "permission name")
      level = scalar.call(value, "permission #{name}")
      raise "permission #{name} must be read-only" unless level == "read"
      declared_permissions << name
    end
    required_permissions = case File.basename(ARGV.fetch(0))
      when "review-gate.yml" then %w[contents issues pull-requests]
      when "delivery-evidence.yml" then %w[contents pull-requests]
      when "validate.yml" then %w[contents]
      else raise "unexpected behavior-v2 workflow"
    end
    missing_permissions = required_permissions - declared_permissions
    raise "missing read permissions: #{missing_permissions.join(", ")}" unless missing_permissions.empty?

    jobs = pairs.call(one.call(root, "jobs", "workflow"), "jobs")
    jobs.each do |job_key, configuration|
      job = scalar.call(job_key, "job ID")
      fields = pairs.call(configuration, "job #{job}")
      if File.basename(ARGV.fetch(0)) == "validate.yml" && job == "plan"
        effective = pairs.call(one.call(fields, "permissions", "validation plan"), "plan permissions")
        actual = effective.map { |key, value| [scalar.call(key, "scope"), scalar.call(value, "permission")] }
        raise "validation plan needs only the declared read scopes" unless actual.sort == [["actions","read"],["contents","read"],["pull-requests","read"],["statuses","read"]]
        raise "validation jobs must inherit only contents read" unless declared_permissions == ["contents"]
      elsif fields.any? { |key, _| scalar.call(key, "job #{job} key") == "permissions" }
        raise "job #{job} must not override permissions"
      end
    end
  ' "$gate" || fail "$gate: violates behavior-v2 trigger or permission invariants"
done
echo "  OK: triggers and effective permissions are structurally bound"

echo "==> review evidence stays inside its enforced budget, and no run polls"
production_request_limit="$(sed -n 's/^[[:space:]]*REST_REQUEST_LIMIT: \([0-9][0-9]*\)$/\1/p' "$review_gate")"
production_evidence_wait_seconds="$(sed -n 's/^[[:space:]]*REVIEW_EVIDENCE_WAIT_SECONDS: \([0-9][0-9]*\)$/\1/p' "$review_gate")"
[ -n "$production_request_limit" ] && [ -n "$production_evidence_wait_seconds" ] \
  || fail "review-gate must declare REST_REQUEST_LIMIT and REVIEW_EVIDENCE_WAIT_SECONDS"
# The driver's CLI (touchstone#1195) reads the deadline from the pinned file
# with exactly this pattern, and fails closed without a match; a second match
# would let a comment or a stray line move the deadline it wakes the gate at.
cli_deadline_matches="$(sed -n -E 's/^[[:space:]]*REVIEW_EVIDENCE_WAIT_SECONDS:[[:space:]]*"?([0-9]+)"?[[:space:]]*(#.*)?$/\1/p' "$review_gate")"
[ "$cli_deadline_matches" = "$production_evidence_wait_seconds" ] \
  || fail "the driver's CLI must read exactly one REVIEW_EVIDENCE_WAIT_SECONDS from $review_gate, got: $cli_deadline_matches"
# Gate behavior contract 4 (AUT-793): no run polls, so the knobs only a
# polling run read must not come back.
for polling_knob in REVIEW_POLL_SECONDS REVIEW_FAST_POLL_SECONDS REVIEW_REQUEST_WAIT_SECONDS review_gate_sleep; do
  if grep -q "$polling_knob" "$review_gate"; then
    fail "$review_gate: $polling_knob reappeared; a contract-4 run evaluates once and never polls"
  fi
done
# AUT-1417 derived this deadline from measurement: every observed review
# landed within five minutes of a request the reviewer acted on, so the
# deadline governs how long to sit on a request that may never be answered,
# not how long a review takes. It sat at 3600 for no measured reason and
# cost an hour per head. Widen it only against a fresh measurement, and
# change these bounds in the same commit.
[ "$production_evidence_wait_seconds" -ge 240 ] \
  || fail "REVIEW_EVIDENCE_WAIT_SECONDS ($production_evidence_wait_seconds) is inside the band where the reviewer still answers; it would cut off reviews that were going to arrive"
[ "$production_evidence_wait_seconds" -le 1200 ] \
  || fail "REVIEW_EVIDENCE_WAIT_SECONDS ($production_evidence_wait_seconds) waits past the measured band, buying latency the measurement says does not exist (AUT-1417)"
# AUT-2765: the per-commit pulls endpoint answers HTTP 500 with an empty body
# for some heads on every attempt (gh: "unexpected end of JSON input"), which
# left hesperus #1371's head unmergeable. The head's open pull requests come
# from the open-pull-request list instead.
! grep -Eq 'commits/\$head/pulls' "$review_gate" \
  || fail "review-gate reads the per-commit pulls endpoint, which can answer 500 for a head every time"
grep -Fq 'api_array "repos/$REPO/pulls?state=open&per_page=100" "$tmp/head-pulls.json"' "$review_gate" \
  || fail "review-gate must find a head's open pull requests in the open-pull-request list"
direct_rest_calls="$(grep -nE '^[[:space:]]*gh api ' "$review_gate" | grep -v 'gh api "\$@"' | grep -v 'gh api graphql' || true)"
[ -z "$direct_rest_calls" ] \
  || fail "review evidence bypasses the enforced REST request boundary: $direct_rest_calls"

budget_fixture="$(mktemp -d)"
awk '
  /touchstone:rest-budget:start/ { copying = 1; next }
  /touchstone:rest-budget:end/ { copying = 0 }
  copying { sub(/^          /, ""); print }
' "$review_gate" >"$budget_fixture/budget.sh"
# shellcheck source=/dev/null
source "$budget_fixture/budget.sh"
tmp="$budget_fixture/evidence"
mkdir -p "$tmp"
printf '0\n' >"$tmp/rest-request-count"
REST_REQUEST_LIMIT=2
budget_calls="$budget_fixture/calls"
: >"$budget_calls"
gh() { printf '%s\n' "$*" >>"$budget_calls"; printf '{}\n'; }
rest_api first >/dev/null || fail "REST budget rejected its first request"
rest_api second >/dev/null || fail "REST budget rejected its boundary request"
if rest_api third >/dev/null 2>&1; then
  fail "REST budget allowed a request beyond its enforced limit"
fi
[ "$(wc -l <"$budget_calls" | tr -d ' ')" -eq 2 ] \
  || fail "REST budget invoked gh after reaching its enforced limit"
REST_REQUEST_LIMIT=20
MAX_EVIDENCE_PAGES=2
printf '0\n' >"$tmp/rest-request-count"
gh() { jq -cn '[range(0;100) | {}]'; }
if api_array 'repos/example/project/issues/1/comments?per_page=100' "$budget_fixture/pages.json" >/dev/null 2>"$budget_fixture/pages.err"; then
  fail "evidence pagination beyond MAX_EVIDENCE_PAGES did not fail closed"
fi
grep -Fq "supported bound of 2 evidence pages" "$budget_fixture/pages.err" \
  || fail "page-bound failure lost its diagnostic: $(cat "$budget_fixture/pages.err")"
unset -f gh
rm -rf "$budget_fixture"
echo "  OK: every REST path crosses the enforced $production_request_limit-request evaluation budget, and no polling knob remains"

echo "==> review-gate resolves only trusted head-prefix result candidates"
resolve_fixture="$(mktemp -d)"
trap 'rm -rf "$resolve_fixture"' EXIT HUP INT TERM
awk '
  /touchstone:rest-budget:start/ { copying = 1; next }
  /touchstone:rest-budget:end/ { copying = 0 }
  copying { sub(/^          /, ""); print }
' "$review_gate" >"$resolve_fixture/budget.sh"
awk '
  /touchstone:abbrev-resolution:start/ { copying = 1; next }
  /touchstone:abbrev-resolution:end/ { copying = 0 }
  copying { sub(/^          /, ""); print }
' "$review_gate" >"$resolve_fixture/resolver.sh"
# shellcheck source=/dev/null
source "$resolve_fixture/budget.sh"
# shellcheck source=/dev/null
source "$resolve_fixture/resolver.sh"
tmp="$resolve_fixture/evidence"
mkdir -p "$tmp"
# Used by the sourced production resolver.
# shellcheck disable=SC2034
REPO=example/project
# shellcheck disable=SC2034
TRUSTED_REVIEWERS=trusted-bot
REST_REQUEST_LIMIT=20
MAX_EVIDENCE_PAGES=4
printf '0\n' >"$tmp/rest-request-count"
resolve_head=1111111abc111111111111111111111111111111
resolve_calls="$resolve_fixture/calls"
: >"$resolve_calls"
gh() {
  [ "$1" = api ] || return 99
  printf '%s\n' "$2" >>"$resolve_calls"
  case "$2" in
    *commits/1111111abc) printf '%s\n' "$resolve_head" ;;
    *commits/1111111) echo 'gh: ambiguous (HTTP 422)' >&2; return 1 ;;
    *) return 98 ;;
  esac
}
cat >"$resolve_fixture/issues.json" <<EOF_RESOLVE
[{"id":1,"user":{"login":"trusted-bot"},"body":"Didn't find any major issues.\n\n**Reviewed commit:** \`1111111abc\`"},
 {"id":2,"user":{"login":"trusted-bot"},"body":"Didn't find any major issues.\n\n**Reviewed commit:** \`1111111abc\`"},
 {"id":3,"user":{"login":"trusted-bot"},"body":"Didn't find any major issues.\n\n**Reviewed commit:** \`1111111\`"},
 {"id":4,"user":{"login":"trusted-bot"},"body":"Old result.\n\n**Reviewed commit:** \`9999999\`"},
 {"id":5,"user":{"login":"impostor"},"body":"Didn't find any major issues.\n\n**Reviewed commit:** \`1111111abc\`"}]
EOF_RESOLVE
resolve_head_prefix_candidates "$resolve_head" "$resolve_fixture/issues.json" \
  "$resolve_fixture/resolved.json" || fail "head-prefix resolution failed"
jq -e --arg head "$resolve_head" '
  .[0].resolved_review_sha == $head
  and .[1].resolved_review_sha == $head
  and .[2].resolved_review_sha == ""
  and (.[3] | has("resolved_review_sha") | not)
  and (.[4] | has("resolved_review_sha") | not)
' "$resolve_fixture/resolved.json" >/dev/null \
  || fail "resolution results are wrong: $(jq -c 'map(.resolved_review_sha)' "$resolve_fixture/resolved.json")"
# One request per unique candidate abbreviation: a repeated abbreviation, a
# stale prefix, and an untrusted author spend nothing beyond the two
# candidates; the ambiguous one records failure instead of a verdict.
[ "$(wc -l <"$resolve_calls" | tr -d ' ')" -eq 2 ] \
  || fail "resolution spent $(wc -l <"$resolve_calls" | tr -d ' ') REST requests, expected 2: $(cat "$resolve_calls")"
grep -q "commits/9999999" "$resolve_calls" \
  && fail "a stale non-prefix abbreviation spent a REST request"
unset -f gh
rm -rf "$resolve_fixture"
trap - EXIT HUP INT TERM
echo "  OK: dedupe, stale prefixes, untrusted authors, and unresolvable candidates are explicit"

echo "==> review-gate evaluates once and never waits (gate behavior contract 4)"
gate_fixture="$(mktemp -d)"
trap 'rm -rf "$gate_fixture"' EXIT HUP INT TERM
awk '
  /touchstone:review-wait:start/ { copying = 1; next }
  /touchstone:review-wait:end/ { copying = 0 }
  copying { sub(/^          /, ""); print }
' "$review_gate" >"$gate_fixture/gate.sh"
# shellcheck source=/dev/null
source "$gate_fixture/gate.sh"
# The deadline that ships, so the boundary cases below test the real bound.
REVIEW_EVIDENCE_WAIT_SECONDS="$production_evidence_wait_seconds"
gate_epoch=1788000000

# $1 label, $2 event, $3 evaluator state, $4 evaluator verdict, $5 age in
# seconds of the head's latest request (`none`: requestedAt is null), $6
# expected result. MOCK_* shape the collaborators; EXPECT_FALLBACK_CALLS
# (default 0) and EXPECT_OUTPUT ('|'-separated fragments) are asserted.
# The fallback answers clean unless a case says otherwise, so a failure proves
# the gate refused to ask it, not that it asked and lost.
run_gate_case() {
  gate_label="$1"
  event_mode="$2"
  gate_state="$3"
  gate_verdict="$4"
  gate_age="$5"
  gate_expected="$6"
  tmp="$gate_fixture/$gate_label"
  mkdir -p "$tmp"
  gate_evaluations=0
  gate_sleeps=0
  gate_fallbacks=0
  gate_now="$gate_epoch"
  if [ "$gate_age" = none ]; then
    gate_requested_at=null
  else
    gate_requested_at="$(jq -n --argjson t $((gate_epoch - gate_age)) '$t | todate')"
  fi
  # Called by the sourced production functions.
  # shellcheck disable=SC2329
  evaluate_once() {
    gate_evaluations=$((gate_evaluations + 1))
    jq -n --arg state "$gate_state" --arg verdict "$gate_verdict" --argjson requestedAt "$gate_requested_at" \
      '{state: $state, verdict: $verdict, requestedAt: $requestedAt, summary: ("summary: " + $state)}' >"$tmp/verdict.json"
  }
  # shellcheck disable=SC2329
  review_gate_now() { printf '%s\n' "$gate_now"; }
  # Any wait is a regression here. Count it and let the clock move, so a
  # polling loop still ends and is reported rather than hanging the suite.
  # shellcheck disable=SC2329
  sleep() {
    gate_sleeps=$((gate_sleeps + 1))
    gate_now=$((gate_now + $1))
  }
  # shellcheck disable=SC2329
  fallback_review() {
    gate_fallbacks=$((gate_fallbacks + 1))
    [ "${MOCK_FALLBACK_VERDICT:-clean}" = clean ]
  }
  # shellcheck disable=SC2329
  provider_unavailable() { [ "${MOCK_PROVIDER_UNAVAILABLE:-false}" = true ]; }
  # shellcheck disable=SC2329
  authorless_pull_request() { [ "${MOCK_AUTHORLESS:-false}" = true ]; }

  if decide_review_gate >"$tmp/output" 2>&1; then gate_actual=success; else gate_actual=failure; fi
  [ "$gate_actual" = "$gate_expected" ] \
    || fail "$gate_label: expected $gate_expected, got $gate_actual: $(cat "$tmp/output")"
  [ "$gate_evaluations" -eq 1 ] \
    || fail "$gate_label: expected exactly one evaluation, got $gate_evaluations"
  [ "$gate_sleeps" -eq 0 ] \
    || fail "$gate_label: the run slept $gate_sleeps time(s); a contract-4 run never waits"
  [ "$gate_fallbacks" -eq "${EXPECT_FALLBACK_CALLS:-0}" ] \
    || fail "$gate_label: expected ${EXPECT_FALLBACK_CALLS:-0} fallback review(s), got $gate_fallbacks"
  if [ -n "${EXPECT_OUTPUT:-}" ]; then
    IFS='|' read -r -a gate_fragments <<<"$EXPECT_OUTPUT"
    for gate_fragment in "${gate_fragments[@]}"; do
      grep -Fq -- "$gate_fragment" "$tmp/output" \
        || fail "$gate_label: output does not say '$gate_fragment': $(cat "$tmp/output")"
    done
  fi
  echo "  OK: $gate_label"
}

# Terminal and clean verdicts end the run as before.
run_gate_case "a-clean-verdict-passes" pull_request success clean none success
run_gate_case "an-invalid-verdict-fails" pull_request failure invalid none failure
run_gate_case "an-unknown-state-fails" pull_request unknown waiting none failure

# One evaluation, no wait: a request younger than the deadline fails at once,
# and says which state it is in and when a re-run can reach the fallback.
EXPECT_OUTPUT="'waiting-review'|is 120s old|in 480s" run_gate_case \
  "a-fresh-request-fails-at-once-naming-state-and-age" pull_request waiting-review waiting 120 failure
EXPECT_OUTPUT="'waiting-review'|is 599s old" run_gate_case \
  "a-request-just-under-the-deadline-does-not-reach-the-fallback" pull_request waiting-review waiting 599 failure

# Past the deadline the request is not coming back, and the fallback answers.
EXPECT_FALLBACK_CALLS=1 EXPECT_OUTPUT="went unanswered past the 600s evidence deadline|satisfied by the fallback" run_gate_case \
  "a-request-at-the-deadline-reaches-the-fallback" pull_request waiting-review waiting 600 success
EXPECT_FALLBACK_CALLS=1 MOCK_FALLBACK_VERDICT=none run_gate_case \
  "an-aged-request-without-a-fallback-verdict-stays-closed" pull_request waiting-review waiting 900 failure

# No request names this head: nothing starts the clock, however long the run
# waits. A bare `@codex review` is a wait hint only (state waiting-review,
# requestedAt null), and never ages into the fallback either.
EXPECT_OUTPUT="'waiting-request'|no review request names" run_gate_case \
  "no-request-for-the-head-fails-at-once-and-says-so" pull_request waiting-request waiting none failure
EXPECT_OUTPUT="'waiting-review'|no review request names" run_gate_case \
  "a-bare-request-never-ages-into-the-fallback" pull_request waiting-review waiting none failure

# A reviewer that said it cannot answer hands over at once, findings or not.
EXPECT_FALLBACK_CALLS=1 MOCK_PROVIDER_UNAVAILABLE=true run_gate_case \
  "an-unavailable-reviewer-hands-over-at-once" pull_request waiting-review waiting 5 success
EXPECT_FALLBACK_CALLS=1 MOCK_PROVIDER_UNAVAILABLE=true run_gate_case \
  "an-unavailable-reviewer-hands-over-before-any-request" pull_request waiting-request waiting none success
EXPECT_FALLBACK_CALLS=1 MOCK_PROVIDER_UNAVAILABLE=true run_gate_case \
  "an-unavailable-reviewer-after-findings-hands-over" pull_request waiting-review findings 5 success

# A bot-authored pull request has no driver to request review.
EXPECT_FALLBACK_CALLS=1 MOCK_AUTHORLESS=true run_gate_case \
  "a-bot-pull-request-reaches-the-fallback" pull_request waiting-request waiting none success

# AUT-1581, vesper#1251: the fallback never overrides a completed findings
# verdict, whatever made the fallback eligible.
EXPECT_OUTPUT="never overrides a completed review|is 900s old" run_gate_case \
  "an-aged-request-never-overrides-findings" pull_request waiting-review findings 900 failure
MOCK_AUTHORLESS=true run_gate_case \
  "a-bot-pull-request-never-overrides-findings" pull_request waiting-review findings none failure

# The merge queue is unchanged: it evaluates once, never reads the request
# clock, and hands an unreviewed head to the fallback.
EXPECT_FALLBACK_CALLS=1 MOCK_FALLBACK_VERDICT=none run_gate_case \
  "merge-group-without-a-fallback-verdict-fails" merge_group waiting-review waiting none failure
EXPECT_FALLBACK_CALLS=1 run_gate_case \
  "merge-group-unreviewed-head-reaches-the-fallback" merge_group waiting-review waiting none success
EXPECT_FALLBACK_CALLS=1 run_gate_case \
  "merge-group-does-not-read-the-request-clock" merge_group waiting-review waiting 5 success
run_gate_case "merge-group-never-overrides-findings" merge_group waiting-review findings 900 failure
EXPECT_FALLBACK_CALLS=1 MOCK_PROVIDER_UNAVAILABLE=true run_gate_case \
  "merge-group-unavailable-reviewer-after-findings" merge_group waiting-review findings none success
unset -f evaluate_once review_gate_now sleep fallback_review provider_unavailable authorless_pull_request
rm -rf "$gate_fixture"
trap - EXIT HUP INT TERM

echo "==> review-gate binds evidence to event PR coordinates"
coordinate_fixture="$(mktemp -d)"
trap 'rm -rf "$coordinate_fixture"' EXIT HUP INT TERM
awk '
  /touchstone:pr-coordinate:start/ { copying = 1; next }
  /touchstone:pr-coordinate:end/ { copying = 0 }
  copying { sub(/^          /, ""); print }
' "$review_gate" >"$coordinate_fixture/coordinate.sh"
# shellcheck source=/dev/null
source "$coordinate_fixture/coordinate.sh"
REPO=example/project
GITHUB_EVENT_PATH="$coordinate_fixture/event.json"
requested_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
requested_base=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
jq -n --arg head "$requested_head" --arg base "$requested_base" \
  '{pull_request:{number:17,head:{sha:$head},base:{sha:$base,ref:"main"}}}' >"$GITHUB_EVENT_PATH"
# Referenced by the sourced production function.
# shellcheck disable=SC2034
GITHUB_EVENT_NAME=pull_request
event_pull_request_coordinates >"$coordinate_fixture/coordinates.json"
jq -e --arg head "$requested_head" --arg base "$requested_base" \
  '. == {mode:"pull_request",number:17,headSha:$head,baseSha:$base,baseRef:"main"}' "$coordinate_fixture/coordinates.json" >/dev/null \
  || fail "pull_request event selected the wrong coordinates"
queue_head=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
jq -n --arg head "$queue_head" --arg base "$requested_base" \
  '{merge_group:{head_ref:("refs/heads/gh-readonly-queue/main/pr-23-" + $base),head_sha:$head,base_sha:$base}}' >"$GITHUB_EVENT_PATH"
# Referenced by the sourced production function.
# shellcheck disable=SC2034
GITHUB_EVENT_NAME=merge_group
event_pull_request_coordinates >"$coordinate_fixture/coordinates.json"
jq -e --arg head "$queue_head" --arg base "$requested_base" \
  '. == {mode:"merge_group",number:23,headSha:$head,baseSha:$base,baseRef:""}' "$coordinate_fixture/coordinates.json" >/dev/null \
  || fail "merge_group event selected the wrong coordinates"
jq -n --arg head "$queue_head" --arg base "$requested_base" \
  '{merge_group:{head_ref:("refs/heads/gh-readonly-queue/main/pr-23-" + $head),head_sha:$head,base_sha:$base}}' >"$GITHUB_EVENT_PATH"
if event_pull_request_coordinates >/dev/null 2>&1; then
  fail "merge_group event accepted a queue ref not bound to its base"
fi

# Called by the sourced production function.
# shellcheck disable=SC2329
gh() {
  [ "$1" = api ] || return 99
  jq -n --argjson number "${GH_FIXTURE_NUMBER:-17}" \
    --arg head "${GH_FIXTURE_HEAD:-$requested_head}" --arg base "${GH_FIXTURE_BASE:-$requested_base}" \
    --arg baseRef "${GH_FIXTURE_BASE_REF:-main}" \
    '{number:$number,head:{sha:$head},base:{sha:$base,ref:$baseRef}}'
}
rest_api() { gh api "$@"; }
fetch_pull_request pull_request 17 "$requested_head" main "$coordinate_fixture/pr.json" \
  || fail "matching PR coordinates were rejected"
for mismatch in number head base-ref; do
  unset GH_FIXTURE_NUMBER GH_FIXTURE_HEAD GH_FIXTURE_BASE GH_FIXTURE_BASE_REF
  case "$mismatch" in
    number) GH_FIXTURE_NUMBER=18 ;;
    head) GH_FIXTURE_HEAD=cccccccccccccccccccccccccccccccccccccccc ;;
    base-ref) GH_FIXTURE_BASE_REF=release ;;
  esac
  if fetch_pull_request pull_request 17 "$requested_head" main "$coordinate_fixture/pr.json" >/dev/null 2>&1; then
    fail "review gate accepted mismatched $mismatch coordinates"
  fi
done
unset GH_FIXTURE_NUMBER GH_FIXTURE_HEAD GH_FIXTURE_BASE GH_FIXTURE_BASE_REF
GH_FIXTURE_BASE=dddddddddddddddddddddddddddddddddddddddd
fetch_pull_request pull_request 17 "$requested_head" main "$coordinate_fixture/pr.json" \
  || fail "pull-request event rejected an advanced base SHA on the same ref"
unset GH_FIXTURE_BASE
GH_FIXTURE_HEAD=cccccccccccccccccccccccccccccccccccccccc
GH_FIXTURE_BASE=dddddddddddddddddddddddddddddddddddddddd
fetch_pull_request merge_group 17 "$queue_head" "" "$coordinate_fixture/pr.json" \
  || fail "merge-group event mistook queue coordinates for PR head/base"
unset GH_FIXTURE_HEAD GH_FIXTURE_BASE
rm -rf "$coordinate_fixture"
trap - EXIT HUP INT TERM
echo "  OK: PR head/ref and queue coordinates fail closed without freezing an advancing base SHA"

# The repository policy requires one literal status context. Keep that name in
# a machine-readable manifest so the policy engine can compare its desired rule
# with its one publisher instead of relying on an ambiguous duplicate context.
command -v jq >/dev/null 2>&1 || fail "jq is required to validate the source contract"
command -v ruby >/dev/null 2>&1 || fail "ruby is required to parse workflow YAML"
jq -e '
  . as $contract
  | .contractVersion == 1
  and .gateBehaviorContractVersion == 4
  and (.requiredStatusCheck
    | type == "string"
    and test("^[A-Za-z0-9][A-Za-z0-9 ._()/-]*\\z"))
  and (.sourceRepository | type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\\z"))
  and (.statusJob | type == "string" and test("^[A-Za-z_][A-Za-z0-9_-]*\\z"))
  and (.statusPublisher | type == "string")
  and (.workflowPaths | type == "array" and length > 0 and length == (unique | length))
  and ($contract.workflowPaths | index($contract.statusPublisher) != null)
  and all(.workflowPaths[];
    type == "string"
    and startswith(".github/workflows/")
    and (endswith(".yml") or endswith(".yaml")))
' "$source_contract" >/dev/null || fail "source contract manifest is malformed"
required_status_check="$(jq -er '.requiredStatusCheck' "$source_contract")"
source_repository="$(jq -er '.sourceRepository' "$source_contract")"
status_job="$(jq -er '.statusJob' "$source_contract")"
status_publisher="$(jq -er '.statusPublisher' "$source_contract")"
manifest_workflow_count="$(jq -r '.workflowPaths | length' "$source_contract")"
repository_workflow_count=0
for gate in \
  "$repo_root"/.github/workflows/*.yml "$repo_root"/.github/workflows/*.yaml \
  "$repo_root"/.github/workflows/.*.yml "$repo_root"/.github/workflows/.*.yaml; do
  [ -f "$gate" ] || continue
  repository_workflow_count=$((repository_workflow_count + 1))
  relative_gate="${gate#"$repo_root"/}"
  jq -e --arg path "$relative_gate" '.workflowPaths | index($path) != null' "$source_contract" >/dev/null \
    || fail "$relative_gate: workflow is absent from the source contract manifest"
  if ! published_jobs="$(ruby -rpsych -e '
    pairs = lambda do |node, label|
      raise "#{label} must be a mapping" unless node.is_a?(Psych::Nodes::Mapping)
      node.children.each_slice(2).to_a
    end
    scalar = lambda do |node, label|
      raise "#{label} must be a scalar" unless node.is_a?(Psych::Nodes::Scalar)
      node.value
    end

    root = Psych.parse_file(ARGV.fetch(0)).root
    root_pairs = pairs.call(root, "workflow")
    root_pairs.each { |key, _| scalar.call(key, "workflow key") }
    jobs_entries = root_pairs.select { |key, _| key.value == "jobs" }
    raise "workflow must declare exactly one jobs mapping" unless jobs_entries.length == 1
    jobs = pairs.call(jobs_entries.first.fetch(1), "jobs")
    seen_jobs = {}
    jobs.each do |job_node, configuration|
      job = scalar.call(job_node, "job ID")
      raise "invalid job ID: #{job.inspect}" unless job.match?(/\A[A-Za-z_][A-Za-z0-9_-]*\z/)
      raise "duplicate job ID: #{job}" if seen_jobs[job]
      seen_jobs[job] = true

      fields = pairs.call(configuration, "job #{job}")
      fields.each { |key, _| scalar.call(key, "job #{job} key") }
      names = fields.select { |key, _| key.value == "name" }
      raise "job #{job} declares name more than once" if names.length > 1
      name = names.empty? ? nil : scalar.call(names.first.fetch(1), "job #{job} name")
      if name && !name.match?(/\A[A-Za-z0-9][A-Za-z0-9 ._()\/-]*\z/)
        raise "job #{job} name must be a literal in the source contract character set"
      end
      effective_name = name || job
      if job == ARGV.fetch(3) && effective_name == ARGV.fetch(1) && ARGV.fetch(4) == ARGV.fetch(5)
        guards = fields.select { |key, _| key.value == "if" }
        raise "status publisher must declare one repository guard" unless guards.length == 1
        guard = scalar.call(guards.first.fetch(1), "status publisher guard")
        expected_guard = "github.repository == " + 39.chr + ARGV.fetch(2) + 39.chr
        raise "status publisher has the wrong repository guard" unless guard == expected_guard
      end
      puts job if effective_name == ARGV.fetch(1)
    end
  ' "$gate" "$required_status_check" "$source_repository" "$status_job" "$relative_gate" "$status_publisher")"; then
    fail "$relative_gate: workflow jobs or names are malformed"
  fi
  if [ -n "$published_jobs" ]; then
    [ "$relative_gate" = "$status_publisher" ] \
      || fail "$relative_gate: duplicates required status '$required_status_check' owned by $status_publisher"
    [ "$published_jobs" = "$status_job" ] \
      || fail "$relative_gate: required status '$required_status_check' must be published only by job $status_job"
  else
    [ "$relative_gate" != "$status_publisher" ] \
      || fail "$relative_gate: source-contract job does not publish '$required_status_check'"
  fi
done
[ "$repository_workflow_count" -eq "$manifest_workflow_count" ] \
  || fail "source contract manifest names $manifest_workflow_count workflows, repository has $repository_workflow_count"

if [ "${TOUCHSTONE_CONTRACT_SELF_TEST:-0}" != 1 ]; then
  fixture="$(mktemp -d)"
  trap 'rm -rf "$fixture"' EXIT HUP INT TERM
  mkdir -p "$fixture/.github"
  cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
  cp "$source_contract" "$fixture/.touchstone-source-contract.json"
  if ! TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 \
    TOUCHSTONE_ENGINE_PATH=/missing/recursive-engine bash "$0" >"$fixture/self-test.out" 2>&1; then
    cat "$fixture/self-test.out" >&2
    fail "recursive source-contract checks reran top-level validation-engine fixtures"
  fi
  rm -r "$fixture"

  expression_status="\${{ '$required_status_check' }}"
  for job_indent in '    ' '      '; do
    for status_key in name "'name'" '"name"' '"na\u006de"'; do
      for status_spelling in "$required_status_check" "$required_status_check   " "'$required_status_check'" "\"$required_status_check\"" "$expression_status"; do
        fixture="$(mktemp -d)"
        trap 'rm -rf "$fixture"' EXIT HUP INT TERM
        mkdir -p "$fixture/.github"
        cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
        cp "$source_contract" "$fixture/.touchstone-source-contract.json"
        printf '%s\n' \
          '# Comments do not end the jobs mapping, regardless of indentation.' \
          '  duplicate-source-contract: # Inline comments preserve a block mapping.' \
          "$job_indent$status_key: $status_spelling" \
          "${job_indent}runs-on: ubuntu-latest" \
          "${job_indent}steps: []" >>"$fixture/$status_publisher"
        if TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
          fail "source contract accepted a duplicate status publisher under another job ID"
        fi
        if [ "$status_spelling" = "$expression_status" ]; then
          grep -Fq "workflow jobs or names are malformed" "$fixture/self-test.out" \
            || fail "expression-based job name did not fail the literal-name invariant"
        else
          grep -Fq "must be published only by job $status_job" "$fixture/self-test.out" \
            || fail "YAML-equivalent duplicate status publisher did not fail for ownership"
        fi
        rm -r "$fixture"
      done
    done
  done
  fixture="$(mktemp -d)"
  trap 'rm -rf "$fixture"' EXIT HUP INT TERM
  mkdir -p "$fixture/.github"
  cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
  cp "$source_contract" "$fixture/.touchstone-source-contract.json"
  printf '  duplicate-source-contract: {name: %s, runs-on: ubuntu-latest, steps: []}\n' \
    "$required_status_check" >>"$fixture/$status_publisher"
  if TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
    fail "source contract accepted a duplicate status publisher in a flow-style job mapping"
  fi
  grep -Fq "must be published only by job $status_job" "$fixture/self-test.out" \
    || fail "flow-style duplicate did not fail for the ownership invariant"
  rm -r "$fixture"

  fixture="$(mktemp -d)"
  trap 'rm -rf "$fixture"' EXIT HUP INT TERM
  mkdir -p "$fixture/.github"
  cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
  hidden_workflow=".github/workflows/.duplicate.yml"
  cp "$fixture/$status_publisher" "$fixture/$hidden_workflow"
  jq --arg path "$hidden_workflow" '.workflowPaths += [$path]' \
    "$source_contract" >"$fixture/.touchstone-source-contract.json"
  if TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
    fail "source contract accepted a dot-prefixed duplicate status publisher"
  fi
  grep -Fq "duplicates required status '$required_status_check'" "$fixture/self-test.out" \
    || fail "dot-prefixed workflow did not fail for duplicate status ownership"
  rm -r "$fixture"

  fixture="$(mktemp -d)"
  trap 'rm -rf "$fixture"' EXIT HUP INT TERM
  mkdir -p "$fixture/.github"
  cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
  cp "$source_contract" "$fixture/.touchstone-source-contract.json"
  printf '%s\n' \
    '  on:' \
    '    name: scheduled source audit' \
    '    runs-on: ubuntu-latest' \
    '    env:' \
    '      RELEASE_DATE: 2026-08-23' \
    '    steps: []' >>"$fixture/$status_publisher"
  if ! TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
    cat "$fixture/self-test.out" >&2
    fail "source contract rejected valid GitHub YAML scalar spellings"
  fi
  rm -r "$fixture"

  for manifest_identifier in requiredStatusCheck sourceRepository statusJob; do
    fixture="$(mktemp -d)"
    trap 'rm -rf "$fixture"' EXIT HUP INT TERM
    mkdir -p "$fixture/.github"
    cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
    jq --arg field "$manifest_identifier" '.[$field] += "\n"' \
      "$source_contract" >"$fixture/.touchstone-source-contract.json"
    if TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
      fail "source contract accepted a trailing newline in $manifest_identifier"
    fi
    grep -Fq "source contract manifest is malformed" "$fixture/self-test.out" \
      || fail "trailing newline in $manifest_identifier did not fail manifest validation"
    rm -r "$fixture"
  done

  for invalid_behavior_version in null '"4"' 3; do
    fixture="$(mktemp -d)"
    trap 'rm -rf "$fixture"' EXIT HUP INT TERM
    mkdir -p "$fixture/.github"
    cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
    jq --argjson version "$invalid_behavior_version" \
      '.gateBehaviorContractVersion = $version' \
      "$source_contract" >"$fixture/.touchstone-source-contract.json"
    if TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
      fail "source contract accepted gate behavior contract version $invalid_behavior_version"
    fi
    grep -Fq "source contract manifest is malformed" "$fixture/self-test.out" \
      || fail "invalid gate behavior contract version did not fail manifest validation"
    rm -r "$fixture"
  done

  for validation_mutation in missing-pull-request quoted-empty-pr pr-closed pr-filtered merge-group-destroyed quoted-write job-write-all plan-write; do
    fixture="$(mktemp -d)"
    trap 'rm -rf "$fixture"' EXIT HUP INT TERM
    mkdir -p "$fixture/.github"
    cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
    cp "$source_contract" "$fixture/.touchstone-source-contract.json"
    case "$validation_mutation" in
      missing-pull-request)
        sed '/^  pull_request:$/d' "$fixture/$status_publisher" >"$fixture/validate.next"
        ;;
      quoted-empty-pr)
        sed 's/^  pull_request:$/  pull_request: ""/' "$fixture/$status_publisher" >"$fixture/validate.next"
        ;;
      pr-closed)
        sed 's/^  pull_request:$/  pull_request:\
    types: [closed]/' "$fixture/$status_publisher" >"$fixture/validate.next"
        ;;
      pr-filtered)
        sed 's/^  pull_request:$/  pull_request:\
    branches: [release]/' "$fixture/$status_publisher" >"$fixture/validate.next"
        ;;
      merge-group-destroyed)
        sed 's/types: \[checks_requested\]/types: [destroyed]/' "$fixture/$status_publisher" >"$fixture/validate.next"
        ;;
      quoted-write)
        sed 's/^  contents: read$/  contents: "write"/' "$fixture/$status_publisher" >"$fixture/validate.next"
        ;;
      plan-write)
        sed 's/^      actions: read$/      actions: write/' "$fixture/$status_publisher" >"$fixture/validate.next"
        ;;
      job-write-all)
        sed '/^    runs-on:/i\
    permissions: write-all' "$fixture/$status_publisher" >"$fixture/validate.next"
        ;;
    esac
    mv "$fixture/validate.next" "$fixture/$status_publisher"
    if TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
      fail "source contract accepted validation mutation $validation_mutation"
    fi
    rm -r "$fixture"
  done

  for behavior_mutation in commented-checksum moving-evaluator-ref bypass-coordinate-validation missing-review-scope missing-delivery-scope; do
    fixture="$(mktemp -d)"
    trap 'rm -rf "$fixture"' EXIT HUP INT TERM
    mkdir -p "$fixture/.github"
    cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
    cp "$source_contract" "$fixture/.touchstone-source-contract.json"
    mutation_workflow="$fixture/.github/workflows/review-gate.yml"
    case "$behavior_mutation" in
      commented-checksum)
        awk '$0 == "          echo \"${evaluator_sha256}  $RUNNER_TEMP/evaluate-v3.jq\" | sha256sum --check --strict" { print "          : # checksum disabled"; next } { print }' \
          "$fixture/.github/workflows/review-gate.yml" >"$fixture/review-gate.next"
        ;;
      moving-evaluator-ref)
        # shellcheck disable=SC2016
        sed 's#/${touchstone_revision}/.github/review-gate/#/main/.github/review-gate/#' \
          "$fixture/.github/workflows/review-gate.yml" >"$fixture/review-gate.next"
        ;;
      bypass-coordinate-validation)
        # shellcheck disable=SC2016
        sed 's#^          fetch_pull_request .*#          gh api "repos/$REPO/pulls/$number" >"$tmp/pr.json"#' \
          "$fixture/.github/workflows/review-gate.yml" >"$fixture/review-gate.next"
        ;;
      missing-review-scope)
        sed '/^  issues: read$/d' "$mutation_workflow" >"$fixture/review-gate.next"
        ;;
      missing-delivery-scope)
        mutation_workflow="$fixture/.github/workflows/delivery-evidence.yml"
        sed '/^  pull-requests: read$/d' "$mutation_workflow" >"$fixture/review-gate.next"
        ;;
    esac
    mv "$fixture/review-gate.next" "$mutation_workflow"
    if TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
      fail "source contract accepted behavior mutation $behavior_mutation"
    fi
    rm -r "$fixture"
  done

  fixture="$(mktemp -d)"
  trap 'rm -rf "$fixture"' EXIT HUP INT TERM
  mkdir -p "$fixture/.github"
  cp -R "$repo_root/.github/workflows" "$fixture/.github/workflows"
  sed 's/^    name: source contract$/    name: source-contract/' \
    "$fixture/$status_publisher" >"$fixture/status-publisher.next"
  mv "$fixture/status-publisher.next" "$fixture/$status_publisher"
  unnamed_workflow=".github/workflows/unnamed-duplicate.yml"
  printf '%s\n' \
    'name: unnamed duplicate' \
    'on: pull_request' \
    'jobs:' \
    '  source-contract:' \
    '    runs-on: ubuntu-latest' \
    '    steps: []' >"$fixture/$unnamed_workflow"
  jq --arg context source-contract --arg path "$unnamed_workflow" \
    '.requiredStatusCheck = $context | .workflowPaths += [$path]' \
    "$source_contract" >"$fixture/.touchstone-source-contract.json"
  if TOUCHSTONE_CONTRACT_ROOT="$fixture" TOUCHSTONE_CONTRACT_SELF_TEST=1 bash "$0" >"$fixture/self-test.out" 2>&1; then
    fail "source contract accepted an unnamed duplicate status publisher"
  fi
  if ! grep -Fq "duplicates required status 'source-contract'" "$fixture/self-test.out"; then
    cat "$fixture/self-test.out" >&2
    fail "unnamed duplicate did not fail for GitHub's effective job name"
  fi
  rm -r "$fixture"
fi

if [ "${TOUCHSTONE_CONTRACT_SELF_TEST:-0}" != 1 ]; then
  echo "==> a pull request with no driver still reaches the fallback"
  authorless_fixture="$(mktemp -d)"
  awk '
    /touchstone:provider-state:start/ { copying = 1; next }
    /touchstone:provider-state:end/ { copying = 0 }
    copying { sub(/^          /, ""); print }
  ' "$review_gate" >"$authorless_fixture/state.sh"

  check_authorless() {
    # $1 expected (yes|no), $2 pr.json contents, $3 label
    (
      tmp="$authorless_fixture"; printf '%s' "$2" >"$tmp/pr.json"
      # shellcheck source=/dev/null
      . "$authorless_fixture/state.sh"
      if authorless_pull_request; then actual=yes; else actual=no; fi
      [ "$actual" = "$1" ] || exit 1
    ) || fail "authorless_pull_request misread '$3' (expected $1)"
    echo "  OK: $3"
  }

  check_authorless yes '{"user":{"login":"dependabot[bot]","type":"Bot"}}' \
    "a Bot-authored pull request has no driver to request review"
  check_authorless yes '{"user":{"login":"renovate[bot]","type":"User"}}' \
    "a [bot] login counts even when the type does not say Bot"
  check_authorless no '{"user":{"login":"henrymodisett","type":"User"}}' \
    "a person-authored pull request still owes a review request"
  check_authorless no '{}' \
    "missing author data is not treated as authorless"
  rm -r "$authorless_fixture"

  echo "==> provider unavailability is an observed state, not an elapsed clock"
  state_fixture="$(mktemp -d)"
  awk '
    /touchstone:provider-state:start/ { copying = 1; next }
    /touchstone:provider-state:end/ { copying = 0 }
    copying { sub(/^          /, ""); print }
  ' "$review_gate" >"$state_fixture/state.sh"

  check_provider_state() {
    # $1 expected (yes|no), $2 evidence json, $3 case name, $4 the evaluator's
    # verdict json (optional; absent means no verdict.json)
    (
      tmp="$state_fixture"; printf '%s' "$2" >"$tmp/evidence.json"
      rm -f "$tmp/verdict.json"
      [ -z "${4:-}" ] || printf '%s' "$4" >"$tmp/verdict.json"
      # shellcheck source=/dev/null
      . "$state_fixture/state.sh"
      if provider_unavailable; then actual=yes; else actual=no; fi
      [ "$actual" = "$1" ] || exit 1
    ) || fail "provider_unavailable misread '$3' (expected $1)"
    echo "  OK: $3"
  }

  trusted='"trustedAuthors":["bot"]'
  quota='You have reached your Codex usage limits for code reviews.'

  check_provider_state yes \
    "{$trusted,\"issueComments\":[{\"user\":{\"login\":\"bot\"},\"created_at\":\"2026-01-02\",\"body\":\"$quota\"}],\"reviews\":[]}" \
    "a current notice from a trusted author is unavailability"

  check_provider_state no \
    "{$trusted,\"issueComments\":[{\"user\":{\"login\":\"stranger\"},\"created_at\":\"2026-01-02\",\"body\":\"$quota\"}],\"reviews\":[]}" \
    "an untrusted author cannot declare the provider down"

  check_provider_state no \
    "{$trusted,\"issueComments\":[{\"user\":{\"login\":\"bot\"},\"created_at\":\"2026-01-01\",\"body\":\"$quota\"}],\"reviews\":[{\"user\":{\"login\":\"bot\"},\"submitted_at\":\"2026-01-02\",\"body\":\"Reviewed commit: abc\"}]}" \
    "a later verdict supersedes an earlier notice"

  check_provider_state yes \
    "{$trusted,\"issueComments\":[{\"user\":{\"login\":\"bot\"},\"created_at\":\"2026-01-03\",\"body\":\"$quota\"}],\"reviews\":[{\"user\":{\"login\":\"bot\"},\"submitted_at\":\"2026-01-02\",\"body\":\"Reviewed commit: abc\"}]}" \
    "a notice after the last verdict is current"

  check_provider_state no \
    "{$trusted,\"issueComments\":[],\"reviews\":[]}" \
    "silence is not unavailability"

  # touchstone#1190, verbatim: Codex answered the head's attest request with an
  # explicit error, naming as missing a commit that existed. That is the
  # reviewer saying it cannot answer. The driver's CLI wakes the gate on any
  # reply, so the gate must read it as unavailability too, or the pull request
  # waits on an answer that is not coming.
  trusted_1190='"trustedAuthors":["chatgpt-codex-connector","chatgpt-codex-connector[bot]"]'
  attest_1190='"@codex review\n\n<!-- touchstone:attest-request head=37792790545bc688a0abc9aa106cc827ada38eec -->\n<!-- touchstone:attest-round head=37792790545bc688a0abc9aa106cc827ada38eec answered=3981670767,3981670780,3981670784,3981784623,3981784633,3981784640 -->"'
  error_1190='"Codex Review: Something went wrong. Try again later by commenting “@codex review”.\n\n```\nProvided git ref 37792790545bc688a0abc9aa106cc827ada38eec does not exist\n```\n\n<details> <summary>ℹ️ About Codex in GitHub</summary>\n<br/>\n\n[Your team has set up Codex to review pull requests in this repo](https://chatgpt.com/codex/cloud/settings/general). Reviews are triggered when you\n- Open a pull request for review\n- Mark a draft as ready\n- Comment \"@codex review\".\n\nIf Codex has suggestions, it will comment; otherwise it will react with 👍.\n\n\n\n\nCodex can also answer questions or update the PR. Try commenting \"@codex address that feedback\".\n            \n</details>"'
  evidence_1190="{$trusted_1190,\"issueComments\":[{\"id\":5622926664,\"user\":{\"login\":\"henrymodisett\"},\"created_at\":\"2026-09-10T17:42:12Z\",\"body\":$attest_1190},{\"id\":5622938910,\"user\":{\"login\":\"chatgpt-codex-connector[bot]\"},\"created_at\":\"2026-09-10T17:43:11Z\",\"body\":$error_1190}],\"reviews\":[]}"

  check_provider_state yes "$evidence_1190" \
    "an explicit error reply to the head's latest request is unavailability (#1190)" \
    '{"requestedAt":"2026-09-10T17:42:12Z"}'

  check_provider_state no "$evidence_1190" \
    "an error reply before the head's latest request answered an earlier one" \
    '{"requestedAt":"2026-09-10T17:50:00Z"}'

  check_provider_state no "$evidence_1190" \
    "an error reply is not bound to a head no request names" \
    '{"requestedAt":null}'

  check_provider_state no "$evidence_1190" \
    "an error reply with no evaluator verdict is not bound to the head"

  check_provider_state no \
    "{$trusted_1190,\"issueComments\":[{\"user\":{\"login\":\"stranger\"},\"created_at\":\"2026-09-10T17:43:11Z\",\"body\":$error_1190}],\"reviews\":[]}" \
    "an untrusted author cannot declare the provider down with an error" \
    '{"requestedAt":"2026-09-10T17:42:12Z"}'

  check_provider_state no \
    "{$trusted_1190,\"issueComments\":[{\"user\":{\"login\":\"chatgpt-codex-connector[bot]\"},\"created_at\":\"2026-09-10T17:43:11Z\",\"body\":$error_1190},{\"user\":{\"login\":\"chatgpt-codex-connector[bot]\"},\"created_at\":\"2026-09-10T18:53:58Z\",\"body\":\"Codex Review: Didn't find any major issues.\"}],\"reviews\":[]}" \
    "a verdict after the error reply supersedes it" \
    '{"requestedAt":"2026-09-10T17:42:12Z"}'

  # A usage or quota notice is account state: it needs no request naming the
  # head, and the driver's CLI wakes on it the same way.
  check_provider_state yes \
    "{$trusted,\"issueComments\":[{\"user\":{\"login\":\"bot\"},\"created_at\":\"2026-01-02\",\"body\":\"$quota\"}],\"reviews\":[]}" \
    "a quota notice counts with no request naming the head" \
    '{"requestedAt":null}'

  rm -r "$state_fixture"

  echo "==> the fallback reviewer fails closed"
  fallback_fixture="$(mktemp -d)"
  awk '
    /touchstone:review-fallback:start/ { copying = 1; next }
    /touchstone:review-fallback:end/ { copying = 0 }
    copying { sub(/^          /, ""); print }
  ' "$review_gate" >"$fallback_fixture/fallback.sh"

  # Only an explicit empty finding set may return 0. Every other outcome must
  # leave the gate exactly as it behaved before the fallback existed.
  run_fallback_case() {
    # $1 case name, $2 http code, $3 response body, $4 diff contents
    (
      tmp="$fallback_fixture/evidence"; mkdir -p "$tmp"
      printf '0\n' >"$tmp/rest-request-count"
      RUNNER_TEMP="$fallback_fixture"; REPO="o/r"; number=1; event_mode=pull_request
      REST_REQUEST_LIMIT=12
        FALLBACK_ENDPOINT="https://example.invalid"; FALLBACK_MODELS="m1,m2"
      FALLBACK_MAX_INPUT_BYTES=100000
      FALLBACK_MAX_COMPLETION_TOKENS=16; FALLBACK_MAX_PROMPT_PRICE=1
      FALLBACK_MAX_COMPLETION_PRICE=1; FALLBACK_CONNECT_TIMEOUT=1; FALLBACK_REQUEST_TIMEOUT=1
      printf 'prompt\n' >"$fallback_fixture/review-prompt.md"
      printf '%s' "$4" >"$fallback_fixture/diff-src"
      rest_api() {
        case "$1" in
          *compare*) cat "$fallback_fixture/diff-src" ;;
          *comments*) return 0 ;;
        esac
      }
      CASE_HTTP="$2"; CASE_BODY="$3"
      curl() {
        local out="" prev=""
        for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
        [ -n "$out" ] && printf '%s' "$CASE_BODY" >"$out"
        printf '%s' "$CASE_HTTP"
      }
      # shellcheck source=/dev/null
      . "$fallback_fixture/fallback.sh"
      fallback_review abc123 def456 >/dev/null 2>&1
    )
  }

  clean_body='{"choices":[{"message":{"content":"{\"summary\":\"ok\",\"findings\":[]}"}}]}'
  finding_body='{"choices":[{"message":{"content":"{\"summary\":\"x\",\"findings\":[{\"severity\":\"P1\",\"file\":\"a\",\"line\":1,\"title\":\"t\",\"body\":\"b\"}]}"}}]}'

  if ! ( export OPENROUTER_API=k; run_fallback_case clean 200 "$clean_body" "diff --git a b" ); then
    fail "fallback reviewer rejected an explicit clean verdict"
  fi
  echo "  OK: an explicit empty finding set passes"

  for case_name in \
    "findings|200|$finding_body|diff --git a b" \
    "malformed|200|{\"choices\":[{\"message\":{\"content\":\"not json\"}}]}|diff --git a b" \
    "no-content|200|{\"choices\":[]}|diff --git a b" \
    "http-500|500|{}|diff --git a b" \
    "empty-diff|200|$clean_body|"
  do
    IFS='|' read -r name code body diff <<<"$case_name"
    if ( export OPENROUTER_API=k; run_fallback_case "$name" "$code" "$body" "$diff" ); then
      fail "fallback reviewer passed the gate on '$name'"
    fi
    echo "  OK: $name is refused"
  done

  # An empty completion is retried exactly once: openrouter/auto picks a model
  # per request, and the billed request already produced nothing.
  (
    tmp="$fallback_fixture/evidence"; mkdir -p "$tmp"
    printf '0\n' >"$tmp/rest-request-count"
    RUNNER_TEMP="$fallback_fixture"; REPO="o/r"; number=1; event_mode=pull_request
    REST_REQUEST_LIMIT=12; OPENROUTER_API=k
    FALLBACK_ENDPOINT="https://example.invalid"; FALLBACK_MODELS="m1,m2"
    FALLBACK_MAX_INPUT_BYTES=100000
    FALLBACK_MAX_COMPLETION_TOKENS=16; FALLBACK_MAX_PROMPT_PRICE=1
    FALLBACK_MAX_COMPLETION_PRICE=1; FALLBACK_CONNECT_TIMEOUT=1; FALLBACK_REQUEST_TIMEOUT=1
    printf 'prompt\n' >"$fallback_fixture/review-prompt.md"
    rest_api() { case "$1" in *compare*) printf 'diff --git a b\n' ;; *comments*) return 0 ;; esac; }
    printf '0\n' >"$fallback_fixture/attempts"
    curl() {
      local out="" prev="" n
      for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
      n=$(( $(cat "$fallback_fixture/attempts") + 1 )); printf '%s\n' "$n" >"$fallback_fixture/attempts"
      if [ "$n" -eq 1 ]; then
        [ -n "$out" ] && printf '%s' '{"model":"m","choices":[{"message":{"content":""},"finish_reason":"stop"}]}' >"$out"
      else
        [ -n "$out" ] && printf '%s' '{"choices":[{"message":{"content":"{\"summary\":\"ok\",\"findings\":[]}"}}]}' >"$out"
      fi
      printf '200'
    }
    # shellcheck source=/dev/null
    . "$fallback_fixture/fallback.sh"
    fallback_review abc123 def456 >/dev/null 2>&1 || exit 1
    [ "$(cat "$fallback_fixture/attempts")" = "2" ] || exit 1
  ) || fail "an empty completion was not retried into a usable verdict"
  echo "  OK: an empty completion is retried once and can then succeed"

  # The gate is read-only and cannot open review threads, so the severity bar
  # is applied here: P0/P1 close the gate, P2/P3 are reported without blocking.
  p2_body='{"choices":[{"message":{"content":"{\"summary\":\"x\",\"findings\":[{\"severity\":\"P2\",\"file\":\"a\",\"line\":1,\"title\":\"t\",\"body\":\"b\"}]}"}}]}'
  p3_body='{"choices":[{"message":{"content":"{\"summary\":\"x\",\"findings\":[{\"severity\":\"P3\",\"file\":\"a\",\"line\":1,\"title\":\"t\",\"body\":\"b\"}]}"}}]}'
  p0_body='{"choices":[{"message":{"content":"{\"summary\":\"x\",\"findings\":[{\"severity\":\"P0\",\"file\":\"a\",\"line\":1,\"title\":\"t\",\"body\":\"b\"}]}"}}]}'
  mixed_body='{"choices":[{"message":{"content":"{\"summary\":\"x\",\"findings\":[{\"severity\":\"P2\",\"file\":\"a\",\"line\":1,\"title\":\"t\",\"body\":\"b\"},{\"severity\":\"P1\",\"file\":\"c\",\"line\":2,\"title\":\"u\",\"body\":\"v\"}]}"}}]}'

  for row in "P2 only|$p2_body|open" "P3 only|$p3_body|open" "P0|$p0_body|closed" "P1 with a P2|$mixed_body|closed"; do
    IFS='|' read -r label rbody expect <<<"$row"
    if ( export OPENROUTER_API=k; run_fallback_case "$label" 200 "$rbody" "diff --git a b" ); then actual=open; else actual=closed; fi
    [ "$actual" = "$expect" ] || fail "severity bar: '$label' left the gate $actual, expected $expect"
    echo "  OK: $label leaves the gate $expect"
  done

  # A reviewer can be wrong. A finding the pull request body refutes by id must
  # stop blocking, and a P0 must be dismissible too -- severity does not decide
  # whether a finding is CORRECT.
  run_dismissal_case() {
    # $1 pr body, $2 response body, $3 expected (open|closed)
    (
      tmp="$fallback_fixture/evidence"; mkdir -p "$tmp"
      printf '0\n' >"$tmp/rest-request-count"
      printf '%s' "$1" | jq -Rs '{body:.}' >"$tmp/pr.json"
      RUNNER_TEMP="$fallback_fixture"; REPO="o/r"; number=1; event_mode=pull_request
      REST_REQUEST_LIMIT=12; OPENROUTER_API=k
      FALLBACK_ENDPOINT="https://example.invalid"; FALLBACK_MODELS="m1,m2"
      FALLBACK_MAX_INPUT_BYTES=100000
      FALLBACK_MAX_COMPLETION_TOKENS=16; FALLBACK_MAX_PROMPT_PRICE=1
      FALLBACK_MAX_COMPLETION_PRICE=1; FALLBACK_CONNECT_TIMEOUT=1; FALLBACK_REQUEST_TIMEOUT=1
      FALLBACK_RELAXED_PROMPT_PRICE=2; FALLBACK_RELAXED_COMPLETION_PRICE=8
      printf 'prompt\n' >"$fallback_fixture/review-prompt.md"
      rest_api() { case "$1" in *compare*) printf 'diff --git a b\n' ;; *comments*) return 0 ;; esac; }
      CASE_BODY="$2"
      curl() { local out="" prev=""; for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
        [ -n "$out" ] && printf '%s' "$CASE_BODY" >"$out"; printf '200'; }
      # shellcheck source=/dev/null
      . "$fallback_fixture/fallback.sh"
      fallback_review abc123 def456 >"$fallback_fixture/dismissal.out" 2>&1
    )
  }

  # The verdict for a head is recorded in the log and reused by a later run
  # for the same head: no second request, and the same finding ids, so a
  # refutation recorded against the first run still applies.
  run_reuse_case() {
    # $1 pr body, $2 recorded verdict (message content JSON), $3 expected (open|closed)
    (
      tmp="$fallback_fixture/evidence"; mkdir -p "$tmp"
      printf '0\n' >"$tmp/rest-request-count"
      printf '%s' "$1" | jq -Rs '{body:.}' >"$tmp/pr.json"
      RUNNER_TEMP="$fallback_fixture"; REPO="o/r"; number=1; event_mode=pull_request
      REST_REQUEST_LIMIT=12; OPENROUTER_API=k
      GITHUB_WORKFLOW=review-gate; GITHUB_RUN_ID=9; GITHUB_RUN_ATTEMPT=2
      FALLBACK_ENDPOINT="https://example.invalid"; FALLBACK_MODELS="m1,m2"
      FALLBACK_MAX_INPUT_BYTES=100000
      FALLBACK_MAX_COMPLETION_TOKENS=16; FALLBACK_MAX_PROMPT_PRICE=1
      FALLBACK_MAX_COMPLETION_PRICE=1; FALLBACK_CONNECT_TIMEOUT=1; FALLBACK_REQUEST_TIMEOUT=1
      FALLBACK_RELAXED_PROMPT_PRICE=2; FALLBACK_RELAXED_COMPLETION_PRICE=8
      printf 'prompt\n' >"$fallback_fixture/review-prompt.md"
      recorded_b64="$(printf '%s' "$2" | jq -c . | base64 | tr -d '\n')"
      rest_api() {
        case "$1" in
          *compare*) printf 'diff --git a b\n' ;;
          *actions/runs\?head_sha=abc123*) printf '{"workflow_runs":[{"id":9,"name":"review-gate","run_number":4},{"id":8,"name":"validate","run_number":3}]}' ;;
          *actions/runs/9/jobs*) printf '{"jobs":[{"id":91,"run_id":9,"run_attempt":1,"status":"completed"},{"id":92,"run_id":9,"run_attempt":2,"status":"in_progress"}]}' ;;
          *actions/jobs/91/logs*) printf '2026-01-01T00:00:00Z Fallback reviewer verdict head=abc123 v=1 json=%s\n' "$recorded_b64" ;;
          *comments*) return 0 ;;
        esac
      }
      curl() { touch "$fallback_fixture/curl-called"; printf '000'; }
      # shellcheck source=/dev/null
      . "$fallback_fixture/fallback.sh"
      fallback_review "${REUSE_EVAL_HEAD:-abc123}" def456 "${REUSE_REVIEWED_HEAD:-}" >"$fallback_fixture/reuse.out" 2>&1
    )
  }
  rm -f "$fallback_fixture/curl-called"
  reuse_p1='{"summary":"x","findings":[{"severity":"P1","file":"a","line":1,"title":"t","body":"b"}]}'
  if run_reuse_case "no dismissals" "$reuse_p1"; then
    fail "a recorded P1 verdict left the gate open"
  fi
  [ ! -e "$fallback_fixture/curl-called" ] || fail "a recorded verdict was on file and the provider was asked again"
  grep -q 'reusing the verdict recorded for abc123 in run 9 attempt 1' "$fallback_fixture/reuse.out" \
    || fail "the reused verdict was not named in the log: $(cat "$fallback_fixture/reuse.out")"
  echo "  OK: a recorded verdict is reused without a new request"
  reuse_id="$(printf '%s|%s' a t | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | cut -c1-16)"
  if ! run_reuse_case "<!-- touchstone:review-dismiss id=$reuse_id reason=refuted -->" "$reuse_p1"; then
    fail "a dismissal recorded against the first run did not apply to the reused verdict"
  fi
  echo "  OK: a refutation of the recorded finding still applies on the re-run"
  # The merge group evaluates the prospective merge sha; the review that
  # admitted the pull request is the one recorded for its head, and it stands.
  rm -f "$fallback_fixture/curl-called"
  if ! REUSE_EVAL_HEAD=mg9999 REUSE_REVIEWED_HEAD=abc123 run_reuse_case "<!-- touchstone:review-dismiss id=$reuse_id reason=refuted -->" "$reuse_p1"; then
    fail "the merge group did not reuse the verdict recorded for the pull request head"
  fi
  [ ! -e "$fallback_fixture/curl-called" ] || fail "the merge group re-reviewed the group head although the pull request head had a recorded verdict"
  grep -q 'reusing the verdict recorded for abc123' "$fallback_fixture/reuse.out" \
    || fail "the merge group did not name the pull request head's verdict: $(cat "$fallback_fixture/reuse.out")"
  echo "  OK: the merge group reuses the verdict recorded for the pull request head"

  p1_id="$(printf '%s|%s' a t | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | cut -c1-16)"
  p1_only='{"choices":[{"message":{"content":"{\"summary\":\"x\",\"findings\":[{\"severity\":\"P1\",\"file\":\"a\",\"line\":1,\"title\":\"t\",\"body\":\"b\"}]}"}}]}'

  if run_dismissal_case "no dismissals here" "$p1_only" ; then
    fail "an undismissed P1 left the gate open"
  fi
  echo "  OK: an undismissed P1 closes the gate"

  if ! run_dismissal_case "refuted: <!-- touchstone:review-dismiss id=$p1_id reason=the runner proves it -->" "$p1_only"; then
    fail "a P1 dismissed by the pull request body still blocked"
  fi
  echo "  OK: a P1 the body refutes by id no longer blocks"

  # A rebase shifts the line. The claim is identical, so the dismissal must
  # still hold -- the scheme this replaced re-blocked a finding already
  # refuted and charged the fix-round budget for it (AUT-1284).
  p1_moved='{"choices":[{"message":{"content":"{\"summary\":\"x\",\"findings\":[{\"severity\":\"P1\",\"file\":\"a\",\"line\":184,\"title\":\"t\",\"body\":\"b\"}]}"}}]}'
  if ! run_dismissal_case "refuted: <!-- touchstone:review-dismiss id=$p1_id reason=the runner proves it -->" "$p1_moved"; then
    fail "a dismissal stopped applying after the finding moved to another line"
  fi
  echo "  OK: a dismissal survives the line moving"

  # A dismissal written under the old line-bearing scheme still matches while
  # the line is unchanged, so the upgrade does not invalidate refutations
  # already recorded in open pull request bodies.
  legacy_p1_id="$(printf '%s|%s|%s' a 1 t | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | cut -c1-16)"
  if ! run_dismissal_case "refuted: <!-- touchstone:review-dismiss id=$legacy_p1_id reason=recorded before the change -->" "$p1_only"; then
    fail "a dismissal recorded under the legacy id scheme stopped being honoured"
  fi
  echo "  OK: a legacy dismissal is still honoured during the transition"

  if run_dismissal_case "<!-- touchstone:review-dismiss id=0000000000000000 reason=wrong id -->" "$p1_only"; then
    fail "a dismissal naming a different finding opened the gate"
  fi
  echo "  OK: a dismissal naming a different finding does not apply"

  # AUT-3297: prose that references a different finding is not its dismissal.
  # Run the actual extracted fallback block with two distinct blocking findings.
  other_id="$(printf '%s|%s' b u | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | cut -c1-16)"
  other_legacy_id="$(printf '%s|%s|%s' b 2 u | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | cut -c1-16)"
  two_findings="$(printf '%s' "$reuse_p1" | jq '.findings += [{severity:"P0",file:"b",line:2,title:"u",body:"second finding"}]')"
  two_response="$(jq -cn --arg content "$two_findings" '{choices:[{message:{content:$content}}]}')"
  for reference_id in "$other_id" "$other_legacy_id"; do
    misleading="<!-- touchstone:review-dismiss id=$p1_id reason=Compare id=$reference_id -->"
    if run_dismissal_case "$misleading" "$two_response"; then
      fail "an ID in explanation text dismissed an unrelated blocking finding ($reference_id)"
    fi
    grep -qF "finding $p1_id (P1 a:1) dismissed by the pull request body: $misleading" "$fallback_fixture/dismissal.out" \
      || fail "the legitimate first dismissal was not applied and logged"
  done
  echo "  OK: canonical and legacy ID references in prose leave the unrelated P0 blocking"

  if run_dismissal_case "<!-- touchstone:review-dismiss id=${p1_id}0 reason=longer field -->" "$p1_only"; then
    fail "a longer marker ID matched a finding's digest prefix"
  fi
  echo "  OK: marker IDs must end at the field boundary"

  misleading="<!-- touchstone:review-dismiss id=$p1_id reason=Compare id=$other_id -->"
  genuine="<!-- touchstone:review-dismiss id=$other_id reason=the second finding is refuted -->"
  legacy="<!-- touchstone:review-dismiss id=$other_legacy_id reason=legacy second dismissal -->"
  if ! run_dismissal_case "$(printf '%s\n' "$misleading" "$legacy" "$genuine")" "$two_response"; then
    fail "two legitimate dismissals did not open the gate"
  fi
  grep -qxF "Fallback reviewer: finding $other_id (P0 b:2) dismissed by the pull request body: $genuine" "$fallback_fixture/dismissal.out" \
    || fail "the audit used explanation text or the legacy record instead of the canonical authorizing marker"
  echo "  OK: the audit names the exact canonical marker, even after misleading prose and a legacy marker"

  for compatible_marker in "$(printf '<!--\ttouchstone:review-dismiss\tid=%s\treason=tabbed -->' "$p1_id")" "<!-- touchstone:review-dismiss id=$p1_id-->"; do
    run_dismissal_case "inline: $compatible_marker" "$p1_only" \
      || fail "supported marker whitespace or an adjacent terminator stopped matching"
  done
  echo "  OK: inline markers, accepted whitespace and an adjacent terminator remain compatible"

  rm -f "$fallback_fixture/curl-called"
  if run_reuse_case "$misleading" "$two_findings"; then
    fail "a reused verdict let explanation text dismiss another finding"
  fi
  [ ! -e "$fallback_fixture/curl-called" ] || fail "the dismissal check requested another provider verdict"
  grep -qF "finding $p1_id (P1 a:1) dismissed by the pull request body: $misleading" "$fallback_fixture/reuse.out" \
    || fail "the reused verdict did not preserve the legitimate dismissal"
  echo "  OK: the reused verdict keeps the unrelated finding blocking without another provider request"

  # A 404 is "no provider satisfied the constraints", so it retries once at the
  # relaxed ceiling and can then succeed. A second 404 is refused.
  (
    tmp="$fallback_fixture/evidence"; mkdir -p "$tmp"
    printf '0\n' >"$tmp/rest-request-count"
    RUNNER_TEMP="$fallback_fixture"; REPO="o/r"; number=1; event_mode=pull_request
    REST_REQUEST_LIMIT=12; OPENROUTER_API=k
    FALLBACK_ENDPOINT="https://example.invalid"; FALLBACK_MODELS="m1,m2"
    FALLBACK_MAX_INPUT_BYTES=100000
    FALLBACK_MAX_COMPLETION_TOKENS=16; FALLBACK_MAX_PROMPT_PRICE=1
    FALLBACK_MAX_COMPLETION_PRICE=1; FALLBACK_CONNECT_TIMEOUT=1; FALLBACK_REQUEST_TIMEOUT=1
    FALLBACK_RELAXED_PROMPT_PRICE=2; FALLBACK_RELAXED_COMPLETION_PRICE=8
    printf 'prompt\n' >"$fallback_fixture/review-prompt.md"
    rest_api() { case "$1" in *compare*) printf 'diff --git a b\n' ;; *comments*) return 0 ;; esac; }
    printf '0\n' >"$fallback_fixture/n404"
    ok_body='{"choices":[{"message":{"content":"{\"summary\":\"ok\",\"findings\":[]}"}}]}'
    curl() {
      local out="" prev="" n
      for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
      n=$(( $(cat "$fallback_fixture/n404") + 1 )); printf '%s\n' "$n" >"$fallback_fixture/n404"
      if [ "$n" -eq 1 ]; then printf '404'; else
        [ -n "$out" ] && printf '%s' "$ok_body" >"$out"; printf '200'
      fi
    }
    # shellcheck source=/dev/null
    . "$fallback_fixture/fallback.sh"
    fallback_review abc123 def456 >/dev/null 2>&1 || exit 1
    jq -e '.provider.max_price.prompt == 2 and .provider.max_price.completion == 8' \
      "$fallback_fixture/fallback/request.json" >/dev/null || exit 1
  ) || fail "a 404 was not retried at the relaxed ceiling"
  echo "  OK: a 404 retries once at the relaxed ceiling and can then succeed"

  # A 200 carrying an error is a provider failure, not model variance: it must
  # be refused and named, not retried as an empty completion.
  err_body='{"error":{"message":"upstream provider returned an invalid response"}}'
  if ( export OPENROUTER_API=k; run_fallback_case "error-in-200" 200 "$err_body" "diff --git a b" ); then
    fail "a 200 carrying a provider error opened the gate"
  fi
  echo "  OK: a provider error inside a 200 is refused"

  # A rate limit is waited out once, because the local tier and the gate draw
  # on the same account and can collide seconds apart.
  (
    tmp="$fallback_fixture/evidence"; mkdir -p "$tmp"
    printf '0\n' >"$tmp/rest-request-count"
    RUNNER_TEMP="$fallback_fixture"; REPO="o/r"; number=1; event_mode=pull_request
    REST_REQUEST_LIMIT=12; OPENROUTER_API=k
    FALLBACK_ENDPOINT="https://example.invalid"; FALLBACK_MODELS="m1,m2"
    FALLBACK_MAX_INPUT_BYTES=100000
    FALLBACK_MAX_COMPLETION_TOKENS=16; FALLBACK_MAX_PROMPT_PRICE=1
    FALLBACK_MAX_COMPLETION_PRICE=1; FALLBACK_CONNECT_TIMEOUT=1; FALLBACK_REQUEST_TIMEOUT=1
    FALLBACK_RELAXED_PROMPT_PRICE=2; FALLBACK_RELAXED_COMPLETION_PRICE=8
    FALLBACK_RATE_LIMIT_BACKOFF=0
    printf 'prompt\n' >"$fallback_fixture/review-prompt.md"
    rest_api() { case "$1" in *compare*) printf 'diff --git a b\n' ;; *comments*) return 0 ;; esac; }
    printf '0\n' >"$fallback_fixture/nrl"
    ok_body='{"choices":[{"message":{"content":"{\"summary\":\"ok\",\"findings\":[]}"}}]}'
    curl() {
      local out="" prev="" n
      for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
      n=$(( $(cat "$fallback_fixture/nrl") + 1 )); printf '%s\n' "$n" >"$fallback_fixture/nrl"
      if [ "$n" -eq 1 ]; then
        [ -n "$out" ] && printf '%s' '{"error":{"message":"Rate limit exceeded"}}' >"$out"
      else
        [ -n "$out" ] && printf '%s' "$ok_body" >"$out"
      fi
      printf '200'
    }
    # shellcheck source=/dev/null
    . "$fallback_fixture/fallback.sh"
    fallback_review abc123 def456 >/dev/null 2>&1 || exit 1
    [ "$(cat "$fallback_fixture/nrl")" = "2" ] || exit 1
  ) || fail "a rate limit was not waited out and retried once"
  echo "  OK: a rate limit is waited out once and can then succeed"

  if ( unset OPENROUTER_API; run_fallback_case nocred 200 "$clean_body" "diff --git a b" ); then
    fail "fallback reviewer passed the gate with no credential configured"
  fi
  echo "  OK: a missing credential never passes"
  rm -r "$fallback_fixture"
fi

# Cross-step shell scope. Everything above asserts on the text of the workflows;
# this asserts the one property that text cannot show, and that a broken pin
# proved matters more than any pattern (46efeaa, AUT-1263). Skipped inside the
# recursive fixture runs, whose roots carry workflows but no tests directory.
if [ -z "${TOUCHSTONE_CONTRACT_SELF_TEST:-}" ]; then
  bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test-run-block-scope.sh" \
    || fail "cross-step shell scope check failed"
  bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test-queue.sh" \
    || fail "runner queue demand check failed"
  # Which labels a local Linux job requires, by event and opt-in.
  python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test-linux-labels.py" \
    || fail "Linux runner label selection check failed"
  # The single-use runner supervisor is validate's boundary for `local`.
  bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test-runner.sh" \
    || fail "runner supervisor check failed"
  # The macOS pool keeps the org credential and root's file work out of the
  # CI account whose jobs share its host.
  bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test-macos-runner.sh" \
    || fail "macOS runner pool check failed"
fi

echo "workflow contract passed"
