#!/usr/bin/env bash
#
# runner/jit.sh -- what every runner supervisor here shares, sourced rather
# than run: its GitHub credential, the runner group it registers into, the
# just-in-time registrations it asks GitHub for, and how it replaces its own
# launchd service. A supervisor sources it from its own directory, so an
# installed copy carries it alongside.
#
# The caller sets ORG, GROUP, LABEL, and TOKEN_FILE before calling these.
#
# Runs under macOS's /bin/bash 3.2: no associative arrays, mapfile, or wait -n.

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

need() {
  command -v "$1" >/dev/null 2>&1 || die "$1 is not on PATH; $2"
}

# service_pid TARGET: the process launchd runs as TARGET (domain/label), or
# nothing when none runs or no service is loaded.
service_pid() {
  { launchctl print "$1" 2>/dev/null || true; } | awk '$1 == "pid" && $2 == "=" { print $3; exit }'
}

# How long replace_service waits, in all, for the service it is replacing to
# leave launchd and for the new one to load.
REPLACE_WAIT=60

# stop_service DOMAIN LABEL PLIST: stops DOMAIN/LABEL, letting a draining
# supervisor's running jobs finish first. replace_service uses it, and so
# does a caller that stops the service without loading another, as the
# fleet's rebuild does before it deletes the VM.
#
# A supervisor that drains (it lets its running jobs finish when told to stop)
# is stopped first with its own signal, not by bootout: launchd kills a
# service 60 s after bootout's signal whatever its ExitTimeOut says, which on
# 2026-11-16 cut off a release job a minute into the drain (#112). The wait
# for that exit is bounded by PLIST's ExitTimeOut, then bootout ends what is
# left. A supervisor that drained exits 0 and, with KeepAlive's
# SuccessfulExit false, stays down; one that launchd starts again in that
# window is new and has no job yet, so the bootout costs it nothing.
stop_service() {
  local domain="$1" label="$2" plist="$3" waited=0 pid limit
  pid="$(service_pid "$domain/$label")"
  if [ -n "$pid" ]; then
    # The installers write the key on one line; launchd's default is 20 s.
    limit="$(sed -n 's:.*<key>ExitTimeOut</key><integer>\([0-9][0-9]*\)</integer>.*:\1:p' "$plist")"
    limit="${limit:-20}"
    log "stopping the running supervisor ($pid); its running jobs have up to ${limit}s to finish"
    launchctl kill TERM "$domain/$label" >/dev/null 2>&1 || true
    while [ "$(service_pid "$domain/$label")" = "$pid" ] && [ "$waited" -lt "$limit" ]; do
      sleep 5
      waited=$((waited + 5))
    done
    [ "$(service_pid "$domain/$label")" != "$pid" ] \
      || log "the supervisor was still running after ${limit}s; launchd ends it now"
  fi
  launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
}

# replace_service DOMAIN LABEL PLIST WHAT: loads PLIST as DOMAIN/LABEL in
# place of whatever is loaded there. DOMAIN is `system` or `gui/<uid>`; WHAT
# names what the service runs ("the pool"), for the message.
#
# launchd may still be ending the old service when bootout returns: a
# supervisor's TERM handler stops each slot and deregisters each runner
# first. A bootstrap in that window fails with the old service already gone,
# which on 2026-10-05 left the macOS pool stopped until a person loaded it by
# hand (AUT-2258). So this waits for the service to leave, then loads the new
# one, trying again for REPLACE_WAIT seconds in all, and if it still will not
# load says what does.
replace_service() {
  local domain="$1" label="$2" plist="$3" what="$4" waited=0 why load
  load="launchctl bootstrap $domain '$plist'"
  [ "$domain" != system ] || load="sudo $load"
  stop_service "$domain" "$label" "$plist"
  # Nothing is loaded over an old service that has not left: launchd would
  # refuse it, and the service still listed would be the one about to exit.
  while launchctl print "$domain/$label" >/dev/null 2>&1; do
    [ "$waited" -lt "$REPLACE_WAIT" ] \
      || die "the service being replaced was still in launchd ${waited}s after its bootout, so the new one was not loaded; $what stops when the old one exits. When 'launchctl print $domain/$label' finds no service, load the new one with: $load"
    sleep 1
    waited=$((waited + 1))
  done
  while :; do
    # A bootstrap that reports failure can still have loaded the service; the
    # old one is gone by here, so a service launchd lists is the new one.
    if why="$(launchctl bootstrap "$domain" "$plist" 2>&1)" || launchctl print "$domain/$label" >/dev/null 2>&1; then
      return 0
    fi
    [ "$waited" -lt "$REPLACE_WAIT" ] \
      || die "launchctl could not load $plist after ${waited}s (${why:-no message}); the old service is stopped and $what is not running. Load it with: $load"
    sleep 2
    waited=$((waited + 2))
  done
}

# A runner that exits this soon after it starts, without having had a job, is a
# quick exit: GitHub gives no job to a runner version it has deprecated, which
# registers, exits and registers again until the organization's API quota is
# gone.
QUICK_EXIT_SECONDS="${RUNNER_QUICK_EXIT_SECONDS:-60}"
QUICK_EXIT_WAIT_MAX=900
# The exit code of a deprecated runner, which it returns only when
# ACTIONS_RUNNER_RETURN_VERSION_DEPRECATED_EXIT_CODE=1; without it, 0.
DEPRECATED_EXIT_CODE=7

# note_runner_exit SLOT EXIT_CODE SECONDS HAD_JOB(yes|no): how long the slot
# waits before it registers again. The caller keeps quick_exits (0 at start)
# and quick_wait (BACKOFF_START at start); this sets wait_for, 0 for no wait.
note_runner_exit() {
  local slot="$1" rc="$2" lived="$3" had_job="$4" cause=""
  wait_for=0
  if [ "$had_job" = yes ] || { [ "$rc" != "$DEPRECATED_EXIT_CODE" ] && [ "$lived" -ge "$QUICK_EXIT_SECONDS" ]; }; then
    quick_exits=0
    quick_wait="$BACKOFF_START"
    return 0
  fi
  quick_exits=$((quick_exits + 1))
  wait_for="$quick_wait"
  quick_wait=$((quick_wait * 2 > QUICK_EXIT_WAIT_MAX ? QUICK_EXIT_WAIT_MAX : quick_wait * 2))
  if [ "$rc" = "$DEPRECATED_EXIT_CODE" ]; then
    cause=". GitHub has deprecated this runner version (exit code $rc): update actions/runner, README \"Runner versions\""
  elif [ "$quick_exits" -ge 3 ]; then
    cause=". $quick_exits quick exits in a row; the likely cause is an outdated actions/runner version, README \"Runner versions\""
  fi
  log "slot $slot: the runner exited ($rc) after ${lived}s without a job; waiting ${wait_for}s before the next registration$cause"
}

# A file's permission bits and owner. GNU stat first: on Linux `stat -f` means
# --file-system and succeeds with the wrong answer, while BSD stat refuses -c.
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
file_owner() { stat -c %U "$1" 2>/dev/null || stat -f %Su "$1"; }

# gh's credential when it cannot use a login keychain: the token file, which
# must be private to its owner, since whoever reads it can register runners.
load_token() {
  local mode
  [ -z "${GH_TOKEN:-}" ] || return 0
  [ -n "$TOKEN_FILE" ] || return 0
  [ -r "$TOKEN_FILE" ] || die "the token file $TOKEN_FILE is missing or unreadable"
  mode="$(file_mode "$TOKEN_FILE")"
  case "$mode" in
    600 | 400) ;;
    *) die "the token file $TOKEN_FILE is mode $mode; make it private: chmod 600 '$TOKEN_FILE'" ;;
  esac
  GH_TOKEN="$(tr -d '[:space:]' <"$TOKEN_FILE")"
  [ -n "$GH_TOKEN" ] || die "the token file $TOKEN_FILE is empty"
  export GH_TOKEN
}

# The one runner group a supervisor registers into, checked as the host's
# trust boundary: exactly one group of that name, visible only to repositories
# named one by one, closed to public repositories, and holding only private
# ones. A public repository takes fork pull requests; if the group ever
# admitted one, a stranger's code could run here. Prints the group's id, or
# dies.
group_id() {
  local groups count gid repos public
  groups="$(gh api --paginate "orgs/$ORG/actions/runner-groups" \
    --jq ".runner_groups[] | select(.name == \"$GROUP\") | {id, visibility, allows_public_repositories} | tojson")" \
    || die "could not list $ORG's runner groups; check 'gh auth status' for admin:org"
  count="$(printf '%s\n' "$groups" | grep -c '"id"' || true)"
  [ "$count" -eq 1 ] || die "expected one runner group named '$GROUP' in $ORG, found $count; create it as README.md \"Runner\" describes"
  printf '%s' "$groups" | jq -e '.visibility == "selected" and .allows_public_repositories == false' >/dev/null \
    || die "runner group '$GROUP' must be visible only to selected repositories and closed to public ones: $groups"
  gid="$(printf '%s' "$groups" | jq -r '.id')"
  repos="$(gh api --paginate "orgs/$ORG/actions/runner-groups/$gid/repositories" \
    --jq '.repositories[] | "\(.full_name) \(.private)"')" \
    || die "could not list the repositories of runner group '$GROUP'"
  [ -n "$repos" ] || die "runner group '$GROUP' has no repositories; no job could reach these runners"
  public="$(printf '%s\n' "$repos" | awk '$2 != "true" { print $1 }')"
  [ -z "$public" ] || die "runner group '$GROUP' admits a repository that is not private: $public"
  printf '%s\n' "$gid"
}

# request_jit NAME GID [EXTRA_LABEL...]: register NAME in runner group GID for
# exactly one job and print GitHub's response, or fail with it. A just-in-time
# registration gets only the labels it is given, not the defaults config.sh
# adds, and every workflow selector requires self-hosted and LABEL.
request_jit() {
  local name="$1" gid="$2" extra=() label
  shift 2
  for label in "$@"; do
    [ -z "$label" ] || extra+=(-f "labels[]=$label")
  done
  gh api -X POST "orgs/$ORG/actions/runners/generate-jitconfig" \
    -f name="$name" -F runner_group_id="$gid" -f "labels[]=self-hosted" -f "labels[]=$LABEL" \
    ${extra[@]+"${extra[@]}"} -f work_folder=_work 2>&1
}

# Best effort: GitHub removes a single-use runner after its job, so a 404 here
# is the normal case. A runner that never took a job would otherwise stay
# registered, offline, until GitHub expires it.
forget_runner() {
  local id="$1"
  [ -n "$id" ] || return 0
  gh api -X DELETE "orgs/$ORG/actions/runners/$id" >/dev/null 2>&1 || true
}
