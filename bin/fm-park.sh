#!/usr/bin/env bash
# fm-park.sh - park a ship lane whose PR or MR only awaits human review, watch
# it while its agent is stopped, relaunch a fresh worker on review activity,
# and clean the lane up once the merge poll sees it merged.
#
# Usage:
#   fm-park.sh gate <task-id> [--expect-head <sha>]
#   fm-park.sh park <task-id> [--on-ci]
#   fm-park.sh resume <task-id> --trigger <text>
#   fm-park.sh land <task-id> [--if-eligible] [--detach]
#   fm-park.sh land <task-id> --queue [--after-captain-tab]
#   fm-park.sh tick
#   fm-park.sh list
#   fm-park.sh run <task-id> park|resume|land [<args>...]   (internal)
#
# gate is read-only: one fresh forge read of the task's recorded pr= (GitHub
# through one gh GraphQL read, GitLab through glab api for the merge request and
# all pages of its discussions), never a cached verdict. It prints "clean head=<sha>" and
# exits 0, or prints one "unclean: <reason>" line per failing condition and
# exits 3; an unreadable forge, an unsupported provider, or a missing pr= exits 1
# and is never clean. Clean means ready to merge except for a human approval:
#   - open and not a draft;
#   - no conflict, not behind its base, mergeability computed (GitHub mergeable
#     MERGEABLE with mergeStateStatus CLEAN, BLOCKED or HAS_HOOKS; GitLab
#     has_conflicts false with detailed_merge_status mergeable or not_approved);
#   - CI green on the current head (GitHub statusCheckRollup SUCCESS or all
#     checks green under github_checks_not_green in bin/fm-pr-lib.sh, which
#     counts only when the gate read every check: a rollup with more than 100
#     checks or with none falls back to the rollup state;
#     GitLab head_pipeline success with its sha the MR's sha); no
#     CI reported on the current head is not green; on GitHub every check the
#     base branch requires has also reported on the head, read with
#     bin/fm-pr-merge.sh's required-check reading (bin/fm-pr-lib.sh), because
#     the rollup holds only checks that reported; an unreadable requirement
#     is unclean;
#   - no changes requested (GitHub reviewDecision; GitLab requested_changes);
#   - zero unresolved review threads, all of them read (a failed GitLab
#     discussions read counts as not all read);
#   - automated reviewers settled: every reviewer bot that has ever posted on
#     the PR has submitted a review bound to the current head (a comment, or a
#     comment edited later, does not prove its review finished), or the quiet
#     window has elapsed since the anchor. The push time is the
#     earliest check suite created on the head commit on GitHub (its committer
#     time only when no check suite exists) and the head pipeline's creation on
#     GitLab; the anchor is the later of that and the newest CI completion on
#     the head, so the window never starts before CI finished. A reviewer bot is a GitHub Bot account or
#     [bot] login, a GitLab group or project access-token bot
#     (group_<n>_bot_..., how CodeRabbit appears on gitlab.com), or a login
#     listed in config/contribution-review-bots. The window is
#     FM_PARK_QUIET_SECS seconds (default 900), so a PR no bot touched parks
#     only after it, never the moment CI turns green.
# With --expect-head, a head other than <sha> is unclean too.
#
# park re-establishes everything itself and accepts no verdict as input. It
# refuses unless: the task is a ship with pr= and an armed merge poll
# (state/<id>.check.sh); its backend can prove a stop and launch a replacement;
# its local copy is clean with HEAD equal to the forge
# head; bin/fm-crew-state.sh reads done or paused and the declared wait is not a
# paused [wait=job] line (the worker's own running job); the agent is idle; the
# steering inbox holds no unhandled message; and the gate is clean. It then
# durably leases a Treehouse slot to the task (treehouse lease, state-only, so a
# later get never hands the copy out and prune never removes it even if the
# endpoint shell dies; bin/fm-teardown.sh's treehouse return releases it),
# evaluates the gate again with --expect-head immediately before the stop,
# acquires the same inbox-delivery lock as fm-send, checks once more that the
# agent is idle, the inbox empty and no job wait declared, writes
# state/<id>.review-park marked pending=1, stops the agent with
# bin/fm-control.sh exit (endpoint, branch, PR, task record, brief, and copy all
# stay), rewrites the record without pending once the stop is confirmed, and
# appends a declared paused: line to the task's status log (reported upward in a
# secondmate home). A refusal before the pending record leaves no record and the
# agent running; a lease already taken stays until teardown, which is harmless.
# A pending record is watched, relaunches on feedback only once its stop is
# confirmed, because a relaunch replaces the agent, and crew state reads it as
# parking. Each tick promotes a pending record to parked once its agent is
# confirmed dead and drops it only if still alive after the stop timeout.
#
# --on-ci keeps the same stop preconditions and substitutes a verified CI
# incident for the green-check condition. The current GitHub head must have a
# declared required check missing or settled red, with a complete check read
# and no unrelated settled red check. CI repair ships are ineligible. Tick
# tries this for projects named in config/ci-down-projects. A confirmed CI
# park frees a home lane and counts toward CI-down build admission until the
# check recovers or the declaration is removed. A green, fully reported head
# stays parked awaiting review. An unrelated error or review activity still
# relaunches the worker. GitLab retains its ordinary review-parking behavior.
#
# resume writes a note naming the PR, the parked head and the trigger, then runs
# bin/fm-control.sh relaunch --note-file, which starts a fresh agent of the
# recorded adapter in the same copy on the same branch with its original brief
# plus that note. A working: line superseding the declared wait is appended just
# before the launch, so the fresh worker's own reports always follow it. Success
# removes the park record; failure keeps it with resume_error=, which crew state
# reports as blocked and which stops tick retrying until resume runs by hand.
#
# land waits for any other park action on the lane to finish, runs
# bin/fm-teardown.sh <task-id> (never --force), so every teardown gate still
# applies, and prints one outcome line naming the lane and its PR. With
# --if-eligible it does nothing unless the lane is eligible for merge-time
# cleanup (land_eligible below: parked, or config/auto-land present). With
# --detach it starts the land as a detached action (below), prints "automatic
# cleanup started", and returns at once; with --queue it only saves the request.
# --after-captain-tab marks that request wait=captain-tab: bin/fm-teardown.sh
# queues it when it refused only because the task's Herdr pane is in the
# captain's active tab, and the tick then starts that cleanup only once
# fm_backend_herdr_pane_in_captain_active_tab no longer holds. A land clears
# the mark before it runs teardown, so only a teardown that queued it again
# keeps it, and that refusal is retried silently rather than reported.
# The request (state/<id>.review-park-land) records the merged PR as pr=, and
# a land holding the lane lock drops a request whose pr= is not the lane's
# current pr= without acting, so a stale request never tears down a lane that
# has moved on to another PR. Only the detached cleanup removes its request,
# after its outcome report is saved (teardown leaves it), so a cleanup killed
# mid-teardown is retried; a request whose task record is gone is dropped by
# the tick. bin/fm-watch.sh runs
# land --if-eligible --detach for every merged lane from its merged-poll path
# after the merge outcome is recorded, also when bin/fm-pr-merge.sh recorded it
# first, which makes the watcher the one owner of a merged lane's teardown.
#
# tick is what bin/fm-watch.sh runs every check interval. With
# neither config/auto-land nor config/park-on-review, and no park record, it exits
# after those file tests. Otherwise, holding state/.review-park-tick.lock (a
# held lock exits silently):
#   - pending merged-lane cleanup requests (state/<id>.review-park-land) are
#     retried when the lane lock is free; outcome reports survive task teardown;
#   - the outcome lines detached actions published since the last tick are
#     collected with this tick's close lines;
#   - each parked lane gets one forge read; a trigger relaunches it, a merge is
#     left to the merge poll, and a close without merge is reported once;
#   - with config/auto-land or config/park-on-review, each other idle ship lane
#     with pr= and an armed merge poll gets one forge read:
#     a close without merge is reported once (marker
#     state/.review-park-closed-<id>), and with config/park-on-review a clean
#     gate parks it.
# Relaunch triggers on a parked lane: the head moved, checks failing, changes
# requested, a merge conflict, any unresolved review thread, or any new
# comment (inline review-thread replies included), review or note created or
# edited after the park (an approval with
# no body is not a comment). A branch merely behind its base is not a trigger. It
# records its outcome and close lines as one check park-on-review wake before
# it removes the reports they came from or marks a close as reported, then
# prints them for the watcher to ring; when the wake cannot be recorded it
# removes and prints nothing, so the next tick retries. A quiet tick prints
# nothing.
#
# A lane action started by tick (park, resume) or by the merge poll (land) runs
# detached, as fm-park.sh run, in its own process group with stdio closed, so it
# outlives the watcher iteration that started it and no tick or watcher budget
# can cut it short. It takes the lane's lock itself (state/.review-park-<id>.lock,
# held by every park, resume and land), so a lane runs one action at a time and
# tick skips a lane whose lock is held. Its stdout outcome line, if any, is
# published as state/.review-park-report-<id>-<epoch>-<pid> (a park refusal
# prints none), and the next tick reports it.
# Forge reads are bounded by FM_PARK_READ_SECS (default 15). Each lifecycle
# call an action makes (bin/fm-control.sh exit or relaunch, bin/fm-teardown.sh)
# is bounded by FM_PARK_ACTION_SECS (default 900), a hang backstop well above
# the bounded waits those owners keep themselves. A whole tick holds only reads
# and action starts and ends within FM_PARK_TICK_SECS (default 180), well under
# the watcher's stale grace: every read is cut to what the tick has left. A tick
# that runs out of time saves the lane it did not reach
# (state/.review-park-tick-next) and the next tick starts there.
# Parked lanes use only the first half of the tick, reserving the rest for
# unparked lanes.
#
# list prints each parked lane: id, PR, parked head, and when it parked.
#
# The record is key=value lines (pr, head, parked_at, slot_leased, pending
# until the stop is confirmed, and resume_error after a failed relaunch), mode
# 0600, published by rename.
# GraphQL and jq programs below are literal, not shell expressions.
# shellcheck disable=SC2016
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
export FM_HOME FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-ci-down-lib.sh
. "$SCRIPT_DIR/fm-ci-down-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"

# The lifecycle owners this script drives; the overrides exist for tests.
CONTROL_BIN="${FM_PARK_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}"
TEARDOWN_BIN="${FM_PARK_TEARDOWN_BIN:-$SCRIPT_DIR/fm-teardown.sh}"
CREW_STATE_BIN="${FM_PARK_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}"
QUIET_SECS=${FM_PARK_QUIET_SECS:-900}
READ_SECS=${FM_PARK_READ_SECS:-15}
ACTION_SECS=${FM_PARK_ACTION_SECS:-900}
TICK_SECS=${FM_PARK_TICK_SECS:-180}
for v in "$QUIET_SECS" "$READ_SECS" "$ACTION_SECS" "$TICK_SECS"; do
  case "$v" in ''|*[!0-9]*) printf 'fm-park: timing overrides must be whole seconds\n' >&2; exit 2 ;; esac
done

usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; }
die() { printf 'fm-park: %s\n' "$*" >&2; exit "${2:-1}"; }

LOCKS_HELD=
release_locks() {
  local lock
  for lock in $LOCKS_HELD; do fm_lock_release "$lock" || true; done
  LOCKS_HELD=
}
cleanup() {
  release_locks
  [ -z "${PARK_TMP:-}" ] || rm -rf -- "$PARK_TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
PARK_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-park.XXXXXX") || die "cannot create a temporary directory"

lock_try() {  # <lock-path>
  fm_lock_try_acquire "$1" || return 1
  LOCKS_HELD="$LOCKS_HELD $1"
}

# The epoch second a tick must end by; empty outside tick.
DEADLINE=
# step_secs <secs> prints that bound cut to what the tick has left, and fails
# once nothing is left.
step_secs() {  # <secs>
  local left
  [ -n "$DEADLINE" ] || { printf '%s\n' "$1"; return 0; }
  left=$(( DEADLINE - $(date +%s) ))
  [ "$left" -gt 0 ] || return 1
  if [ "$left" -lt "$1" ]; then printf '%s\n' "$left"; else printf '%s\n' "$1"; fi
}
lane_lock() { printf '%s/.review-park-%s.lock' "$STATE" "$1"; }

# Succeeds while another park action holds the lane.
lane_busy() {  # <id>
  local lock
  lock=$(lane_lock "$1")
  fm_lock_try_acquire "$lock" || return 0
  fm_lock_release "$lock" || true
  return 1
}

# Starts fm-park.sh run <id> <verb> <args...> detached: its own process group
# (so a bound on the caller's group cannot reach it), nohup, and stdio closed
# (so it holds no pipe of the watcher open), in a subshell that returns at once.
action_start() {  # <id> <verb> <args...>
  ( set -m 2>/dev/null || true
    nohup "$SCRIPT_DIR/fm-park.sh" run "$@" </dev/null >/dev/null 2>&1 & )
}

# Publishes one outcome line for the next tick to report.
report_write() {  # <id> <line>
  local tmp
  tmp=$(mktemp "$STATE/.review-park.XXXXXX") || return 1
  if ! { printf '%s\n' "$2" > "$tmp" && mv -f -- "$tmp" "$STATE/.review-park-report-$1-$(date +%s)-$$"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

agent_idle() {  # <id>
  local verdict
  verdict=$(fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE" 2>/dev/null || true)
  case "$verdict" in idle\ *) return 0 ;; *) return 1 ;; esac
}

# 0 when the worker's newest own declaration is a [wait=job] pause. The overdue
# alert the supervisor writes for the lane, its answer, and captain-held lines
# are not the worker's declarations and are read past.
job_wait_declared() {  # <id>
  local id=$1 line verb key tmp=$PARK_TMP/job-wait
  [ -f "$STATE/$id.status" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    status_line_verb "$line" verb
    case "$verb" in
      "$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT") continue ;;
      blocked)
        _fm_decision_key "$line" "" key || key=
        [ "$key" != "paused-overdue-$id" ] || continue
        ;;
    esac
    printf '%s\n' "$line"
  done < "$STATE/$id.status" > "$tmp" || return 0
  status_is_job_wait "$(status_declared_wait_line "$tmp")"
}

# An idle agent with no instruction waiting for it and no declared wait for its
# own running job; prints the refusal and returns 1 otherwise.
agent_quiet() {  # <id>
  if job_wait_declared "$1"; then
    echo "the worker declared a wait for its own running job (paused [wait=job])"; return 1
  fi
  if find "$STATE/$1.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | grep -q .; then
    echo "an instruction is waiting in the steering inbox"; return 1
  fi
  agent_idle "$1" || { echo "the agent is not idle ($(fm_busy_classify_meta "$STATE/$1.meta" "$1" "$STATE" 2>/dev/null || echo unknown))"; return 1; }
}

task_id_ok() { [ -n "$1" ] && fm_pr_task_id_valid "$1"; }

record_path() { printf '%s/%s.review-park' "$STATE" "$1"; }
record_get() { fm_meta_get "$(record_path "$1")" "$2"; }

record_write() {  # <id> <key=value>...
  local id=$1 tmp dest
  shift
  dest=$(record_path "$id")
  tmp=$(mktemp "$STATE/.review-park.XXXXXX") || return 1
  if ! { printf '%s\n' "$@" > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Change one field or remove it when no value is supplied. The lane lock
# serializes this with park, resume and land.
record_patch() {  # <id> <key> [value]
  local id=$1 key=$2 line
  local -a fields=()
  while IFS= read -r line; do
    case "$line" in "$key="*) ;; *) fields+=("$line") ;; esac
  done < "$(record_path "$id")" || return 1
  [ "$#" -lt 3 ] || fields+=("$key=$3")
  record_write "$id" ${fields[@]+"${fields[@]}"}
}

status_append() {  # <id> <line>
  printf '%s\n' "$2" >> "$STATE/$1.status"
}

review_bots_json() {
  [ -f "$CONFIG/contribution-review-bots" ] || { printf '[]\n'; return 0; }
  jq -Rn '[inputs | gsub("^\\s+|\\s+$"; "") | select(length > 0 and (startswith("#") | not))]' \
    "$CONFIG/contribution-review-bots"
}

# --- forge snapshot ---------------------------------------------------------
# snapshot <pr-url> prints one normalized JSON object, the only input the gate
# and trigger programs read, so both providers share one decision procedure.

GITHUB_QUERY='query($owner:String!,$repo:String!,$number:Int!,$endCursor:String){repository(owner:$owner,name:$repo){pullRequest(number:$number){
  state isDraft headRefOid baseRefName mergeable mergeStateStatus reviewDecision
  commits(last:1){nodes{commit{oid committedDate checkSuites(first:100){nodes{createdAt}} statusCheckRollup{state contexts(first:100){pageInfo{hasNextPage} nodes{__typename ... on CheckRun{name status conclusion startedAt completedAt} ... on StatusContext{context state createdAt}}}}}}}
  reviewThreads(first:100){totalCount nodes{isResolved comments(last:100){totalCount nodes{author{login __typename} createdAt updatedAt}}}}
  reviews(last:100){totalCount nodes{author{login __typename} state body submittedAt updatedAt commit{oid}}}
  comments(first:100,after:$endCursor){totalCount nodes{author{login __typename} createdAt updatedAt} pageInfo{hasNextPage endCursor}}
}}}'

GITHUB_NORMALIZE='
  .data.repository.pullRequest as $p
  | if ($p | type) != "object" then error("no pull request") else . end
  | ($p.commits.nodes[0].commit) as $c
  | if ($c.oid // "") != $p.headRefOid then error("head commit read is incoherent") else . end
  | ($c.statusCheckRollup) as $r
  | {
      provider: "github",
      state: ($p.state | ascii_downcase),
      draft: ($p.isDraft == true),
      head: $p.headRefOid,
      checks_complete: ($r == null or $r.contexts.pageInfo.hasNextPage == false),
      merge_status: ($p.mergeStateStatus // "UNKNOWN"),
      conflict: (if $p.mergeable == "CONFLICTING" or $p.mergeStateStatus == "DIRTY" then "conflict"
                 elif $p.mergeStateStatus == "BEHIND" then "behind"
                 elif $p.mergeable == "UNKNOWN" or $p.mergeStateStatus == "UNKNOWN" then "unknown"
                 else "none" end),
      blocked_other: (if ($p.mergeStateStatus // "UNKNOWN") | IN("CLEAN","BLOCKED","HAS_HOOKS","DIRTY","BEHIND","UNKNOWN","DRAFT","UNSTABLE")
                      then null else $p.mergeStateStatus end),
      ci: (if $r == null then "none"
           elif $r.state == "SUCCESS" or ($checks_green and $r.contexts.pageInfo.hasNextPage == false
             and ($r.contexts.nodes | length) > 0) then "success"
           elif ($r.state | IN("FAILURE","ERROR")) then "failure" else "pending" end),
      ci_done_at: ([$r.contexts.nodes[]? | (.completedAt // .createdAt)] | map(select(. != null)) | max),
      pushed_at: ([$c.checkSuites.nodes[]?.createdAt | select(. != null)] | min // $c.committedDate),
      changes_requested: ($p.reviewDecision == "CHANGES_REQUESTED"),
      threads_unresolved: ([$p.reviewThreads.nodes[] | select(.isResolved | not)] | length),
      threads_complete: ($p.reviewThreads.totalCount <= ($p.reviewThreads.nodes | length)),
      comments_complete: (($p.comments.totalCount // -1) <= ($p.comments.nodes | length)
        and $p.comments.pageInfo.hasNextPage == false
        and ($p.reviews.totalCount // -1) <= ($p.reviews.nodes | length)
        and ([$p.reviewThreads.nodes[]? | (.comments.totalCount // -1) <= (.comments.nodes | length)] | all)),
      activity: (
        [$p.comments.nodes[] | {author: (.author.login // "ghost"), bot: (.author.__typename == "Bot"),
          at: .createdAt, touched: (.updatedAt // .createdAt), on_head: false, approval_only: false}]
        + [$p.reviews.nodes[] | {author: (.author.login // "ghost"), bot: (.author.__typename == "Bot"),
          at: .submittedAt, touched: (.updatedAt // .submittedAt), on_head: (.commit.oid == $p.headRefOid),
          approval_only: (.state == "APPROVED" and ((.body // "") | length) == 0)}]
        + [$p.reviewThreads.nodes[].comments.nodes[]? | {author: (.author.login // "ghost"), bot: (.author.__typename == "Bot"),
          at: .createdAt, touched: (.updatedAt // .createdAt), on_head: false, approval_only: false}]
        | map(select(.at != null)))
    }'

# The third input is false when the discussions read failed, so threads_complete
# reports that the same way a truncated GitHub read does.
GITLAB_NORMALIZE='
  .[0] as $mr | .[1] as $d
  | if ($mr | type) != "object" or ($d | type) != "array" then error("invalid merge request read") else . end
  | ($mr.detailed_merge_status // "unchecked") as $s
  | ($mr.head_pipeline | if . != null and .sha == $mr.sha then . else null end) as $hp
  | ($hp.status // null) as $ps
  | {
      provider: "gitlab",
      state: (if $mr.state == "opened" then "open" else $mr.state end),
      draft: (($mr.draft // $mr.work_in_progress // false) == true),
      head: $mr.sha,
      merge_status: $s,
      conflict: (if $mr.has_conflicts == true or ($s | IN("conflict","broken_status")) then "conflict"
                 elif $s == "need_rebase" then "behind"
                 elif ($s | IN("checking","unchecked","preparing","approvals_syncing")) then "unknown"
                 else "none" end),
      blocked_other: (if $s | IN("mergeable","not_approved","conflict","broken_status","need_rebase","checking",
                                 "unchecked","preparing","approvals_syncing","requested_changes","draft_status",
                                 "ci_must_pass","ci_still_running","discussions_not_resolved","not_open")
                      then null else $s end),
      ci: (if $ps == null then "none" elif $ps == "success" then "success"
           elif ($ps | IN("failed","canceled")) then "failure" else "pending" end),
      ci_done_at: ($hp.finished_at // null),
      pushed_at: ($hp.created_at // null),
      changes_requested: ($s == "requested_changes"),
      threads_unresolved: ([$d[].notes[]? | select(.resolvable == true and .resolved != true)] | length),
      threads_complete: (.[2] == true),
      comments_complete: true,
      activity: [$d[] | .notes[]? | select(.system != true)
        | {author: (.author.username // "ghost"), bot: false, at: .created_at,
           touched: (.updated_at // .created_at), on_head: false, approval_only: false}]
    }'

# Read branch requirements through the merge gate's existing forge helpers.
github_requirements() {  # <graphql-json>
  local raw=$1 base head rollup secs
  base=$(printf '%s' "$raw" | jq -er '.data.repository.pullRequest.baseRefName | select(type == "string" and length > 0)') || return 1
  head=$(printf '%s' "$raw" | jq -r '.data.repository.pullRequest.headRefOid')
  rollup=$(printf '%s' "$raw" | jq -c '{statusCheckRollup: (.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [])}') || return 1
  secs=$(step_secs "$READ_SECS") || return 1
  fm_run_timed "$secs" bash -c '
    . "$1/fm-pr-lib.sh"
    PR_OWNER=$2 PR_REPO=$3
    github_read_required_contexts "$4" && github_read_required_producers "$5" || exit 1
    missing=$(github_required_checks_missing "$6" "$FM_PR_GITHUB_REQUIRED" "$FM_PR_GITHUB_PRODUCERS") || exit 1
    jq -c --arg missing "$missing" \
      "{required: map(.context) | unique, required_missing: (\$missing | split(\"\\n\") | map(select(length > 0)))}" \
      <<< "$FM_PR_GITHUB_REQUIRED"' \
    _ "$SCRIPT_DIR" "$FM_PR_OWNER" "$FM_PR_REPO" "$base" "$head" "$rollup" 2>/dev/null
}

# --required adds GitHub branch requirements, missing checks (null on an
# unreadable requirement), and settled red check names.
snapshot() {  # <pr-url> [--required]
  local url=$1 raw mr discussions enc secs snap requirements complete rollup red
  fm_pr_url_parse "$url" || return 1
  case "$FM_PR_PROVIDER" in
    github)
      command -v gh >/dev/null 2>&1 || return 1
      fm_pr_github_host_export "$FM_PR_HOST"
      secs=$(step_secs "$READ_SECS") || return 1
      raw=$(fm_run_timed "$secs" gh api graphql --paginate --slurp -f query="$GITHUB_QUERY" \
        -F "owner=${FM_PR_PATH%%/*}" -F "repo=${FM_PR_PATH#*/}" -F "number=$FM_PR_NUMBER" 2>/dev/null) || return 1
      raw=$(printf '%s' "$raw" | jq -ce '
        select(type == "array" and length > 0)
        | select(all(.[]; .errors == null and .data.repository.pullRequest != null))
        | map(.data.repository.pullRequest) as $pages
        | select(all($pages[]; .headRefOid == $pages[0].headRefOid))
        | {data:{repository:{pullRequest:($pages[0] + {comments:($pages[0].comments + {
            totalCount:$pages[-1].comments.totalCount,
            pageInfo:$pages[-1].comments.pageInfo,
            nodes:[$pages[] | .comments.nodes[]?]})})}}}' 2>/dev/null) || return 1
      rollup=$(printf '%s' "$raw" | jq -c '{statusCheckRollup: (.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [])}') || return 1
      red=$(github_checks_not_green "$rollup") || return 1
      snap=$(printf '%s' "$raw" | jq -c --argjson checks_green "$([ -z "$red" ] && echo true || echo false)" "$GITHUB_NORMALIZE" 2>/dev/null) || return 1
      [ "${2-}" = --required ] || { printf '%s\n' "$snap"; return 0; }
      requirements=$(github_requirements "$raw") || requirements='{"required_missing":null}'
      red=$(github_checks_not_green "$rollup" true) || return 1
      printf '%s' "$snap" | jq -c --argjson requirements "$requirements" --arg red "$red" \
        '. + $requirements + {settled_red: ($red | split("\n") | map(select(length > 0)))}'
      ;;
    gitlab)
      command -v glab >/dev/null 2>&1 || return 1
      enc=$(jq -rn --arg p "$FM_PR_PATH" '$p | @uri')
      secs=$(step_secs "$READ_SECS") || return 1
      mr=$(fm_run_timed "$secs" glab api --hostname "$FM_PR_HOST" \
        "projects/$enc/merge_requests/$FM_PR_NUMBER" 2>/dev/null) || return 1
      secs=$(step_secs "$READ_SECS") || return 1
      # A failed merge request read above means the forge is unreadable and
      # retries; a failed discussions read here reports incomplete threads.
      # --paginate prints one JSON array per page; together they are one list.
      if discussions=$(fm_run_timed "$secs" glab api --paginate --hostname "$FM_PR_HOST" \
          "projects/$enc/merge_requests/$FM_PR_NUMBER/discussions?per_page=100" 2>/dev/null) \
        && [ -n "$discussions" ] \
        && discussions=$(printf '%s\n' "$discussions" \
          | jq -cs '[.[] | if type == "array" then .[] else error("invalid discussions page") end]' 2>/dev/null); then
        complete=true
      else
        discussions='[]'
        complete=false
      fi
      printf '%s\n%s\n%s\n' "$mr" "$discussions" "$complete" | jq -cs "$GITLAB_NORMALIZE" 2>/dev/null
      ;;
    *) return 1 ;;
  esac
}

JQ_TIME='def ts: if . == null then null else (try (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) catch null) end;'

# Only an explicit confirmed incident plus matching current required check
# evidence may substitute for green. Other terminal failures need attention.
CI_CHECK_PROGRAM='
  def incident_check:
    if .provider == "github" and .checks_complete and .required_missing != null
       and (.settled_red - $outage | length) == 0
       and (.ci != "failure" or (.settled_red | length) > 0)
    then .required as $required | (.required_missing + .settled_red | unique)
       | map(. as $check | select(($required | index($check)) and ($outage | index($check))))
       | first // ""
    else "" end;'
GATE_PROGRAM="$JQ_TIME$CI_CHECK_PROGRAM"'
  def isbot: .bot or (.author | test("\\[bot\\]$")) or (.author | test("^(group|project)_[0-9]+_bot_"))
    or (.author as $a | any($bots[]; . == $a));
  . as $s
  | incident_check as $ci_check
  | ($s.pushed_at | ts) as $pushed
  | ([($s.ci_done_at | ts), $pushed] | map(select(. != null)) | max) as $anchor
  | ([$s.activity[] | select(isbot) | .author] | unique) as $seen
  | (if $anchor == null then null else ($anchor + $quiet - $now) end) as $left
  | ($anchor != null and ($left <= 0 or (($seen | length) > 0
       and all($seen[]; . as $b | any($s.activity[]; .author == $b and .on_head))))) as $settled
  | [
      (if $s.state != "open" then "the PR is \($s.state)" else empty end),
      (if $s.draft then "the PR is a draft" else empty end),
      (if $expect != "" and $s.head != $expect then "the head moved from \($expect[0:12]) to \($s.head[0:12])" else empty end),
      (if $s.conflict == "conflict" then "the PR has merge conflicts"
       elif $s.conflict == "behind" then "the branch is behind its base"
       elif $s.conflict == "unknown" then "mergeability is not computed yet (\($s.merge_status))" else empty end),
      (if $s.blocked_other != null then "the forge reports merge status \($s.blocked_other)" else empty end),
      (if $on_ci and $ci_check == "" then "no configured CI incident is blocking this head"
       elif ($on_ci | not) and $s.ci != "success" then "CI is \($s.ci) on head \($s.head[0:12])" else empty end),
      (if $on_ci or ($s | has("required_missing") | not) then empty
       elif $s.required_missing == null then "the required checks of the base branch could not be read"
       elif ($s.required_missing | length) > 0 then "required check(s) \($s.required_missing | join(", ")) have not reported on head \($s.head[0:12])"
       else empty end),
      (if $s.changes_requested then "changes are requested" else empty end),
      (if $s.threads_unresolved > 0 then "\($s.threads_unresolved) review thread(s) unresolved" else empty end),
      (if ($s.threads_complete | not) then "review threads could not all be read" else empty end),
      (if ($s.comments_complete | not) then "review comments could not all be read" else empty end),
      (if $settled or $s.ci != "success" then empty
       elif ($seen | length) > 0 then "automated reviewers (\($seen | join(", "))) have not submitted a review of this head; quiet window \($left)s left"
       else "no automated reviewer has submitted a review of this head; quiet window \($left)s left" end)
    ]
  | {clean: (length == 0), head: $s.head, ci_check: $ci_check, reasons: .}'

TRIGGER_PROGRAM="$JQ_TIME$CI_CHECK_PROGRAM"'
  . as $s
  | incident_check as $ci_check
  | {
      state: $s.state,
      recovered: ($s.ci == "success" and $s.required_missing == [] and $s.checks_complete),
      triggers: [
        (if $s.head != $head then "the head moved to \($s.head[0:12])" else empty end),
        (if $s.ci == "failure" and $ci_check == "" and ($ci_park | not or $s.required_missing != null or ($outage | length) == 0) then "checks are failing on \($s.head[0:12])" else empty end),
        (if $s.changes_requested then "changes were requested" else empty end),
        (if $s.conflict == "conflict" then "the PR has merge conflicts" else empty end),
        (if $s.threads_unresolved > 0 then "\($s.threads_unresolved) review thread(s) unresolved" else empty end),
        (if ($s.threads_complete | not) then "review threads could not all be read" else empty end),
        (if ($s.comments_complete | not) then "review comments could not all be read" else empty end),
        ([$s.activity[] | select(([.at, .touched] | map(ts // 0) | max) >= $parked and (.approval_only | not)) | .author] | unique
         | if length > 0 then "new comments from \(join(", "))" else empty end)
      ]
    }'

# List the project incident checks for an ordinary publish lane.
outage_for_meta() {  # <meta-file>
  [ "$(fm_meta_get "$1" ci_unblocking)" != 1 ] || return 0
  fm_ci_down_checks "$CONFIG" "$(fm_meta_get "$1" project)"
}

evaluate_snapshot() {  # <snapshot> <expect-head> [--on-ci <newline-separated-checks>]
  local bots on_ci=false
  bots=$(review_bots_json) || return 1
  [ "${3-}" != --on-ci ] || on_ci=true
  printf '%s' "$1" | jq -c --argjson now "$(date +%s)" --argjson quiet "$QUIET_SECS" \
    --arg expect "$2" --argjson bots "$bots" --argjson on_ci "$on_ci" \
    --arg checks "${4-}" '($checks | split("\n") | map(select(length > 0))) as $outage | '"$GATE_PROGRAM"
}

gate_eval() {  # <id> <expect-head> [--on-ci]
  local id=$1 pr snap checks=''
  pr=$(fm_meta_get "$STATE/$id.meta" pr)
  [ -n "$pr" ] || return 1
  if [ "${3-}" = --on-ci ]; then
    checks=$(outage_for_meta "$STATE/$id.meta") || return 1
  fi
  snap=$(snapshot "$pr" --required) || return 1
  evaluate_snapshot "$snap" "$2" "${3-}" "$checks"
}

gate_print() {  # <gate-json>; returns 0 clean, 3 unclean
  if [ "$(printf '%s' "$1" | jq -r .clean)" = true ]; then
    printf 'clean head=%s\n' "$(printf '%s' "$1" | jq -r .head)"
    return 0
  fi
  printf '%s' "$1" | jq -r '.reasons[] | "unclean: " + .'
  return 3
}

cmd_gate() {
  local id=${1-} expect='' result
  task_id_ok "$id" || die "usage: fm-park.sh gate <task-id> [--expect-head <sha>]" 2
  shift
  if [ "${1-}" = --expect-head ]; then
    expect=${2-}
    fm_pr_head_valid "$expect" || die "--expect-head needs a full commit sha" 2
  fi
  [ -f "$STATE/$id.meta" ] || die "no task record for $id"
  result=$(gate_eval "$id" "$expect") || die "could not read the PR for $id from its forge"
  gate_print "$result"
}

# --- park ------------------------------------------------------------------

# Local preconditions that make a park reversible: an armed merge poll, a clean
# copy at the forge head, a worker that finished its turn and reported, and no
# instruction waiting for it. Prints the first refusal and returns 1.
park_preflight() {  # <id>
  local id=$1 meta kind pr wt crew secs backend
  meta="$STATE/$id.meta"
  [ -f "$meta" ] || { echo "no task record"; return 1; }
  backend=$(fm_backend_of_meta "$meta")
  if ! fm_control_backend_state_verified "$backend" ||
    ! fm_control_backend_exit_supported "$backend" ||
    ! fm_control_backend_relaunch_supported "$backend"; then
    echo "the ${backend:-unknown} backend cannot stop and relaunch the agent"; return 1
  fi
  kind=$(fm_meta_get "$meta" kind)
  [ "${kind:-ship}" = ship ] || { echo "only a ship lane can park (kind=$kind)"; return 1; }
  pr=$(fm_meta_get "$meta" pr)
  [ -n "$pr" ] || { echo "no PR is recorded (pr=)"; return 1; }
  if ! fm_pr_url_parse "$pr" || { [ "$FM_PR_PROVIDER" != github ] && [ "$FM_PR_PROVIDER" != gitlab ]; }; then
    echo "parking supports GitHub pull requests and GitLab merge requests only"; return 1
  fi
  [ -f "$STATE/$id.check.sh" ] || { echo "no merge poll is armed (run bin/fm-pr-check.sh first)"; return 1; }
  [ ! -e "$(record_path "$id")" ] || { echo "already parked"; return 1; }
  wt=$(fm_meta_get "$meta" worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || { echo "the local copy is missing"; return 1; }
  [ -z "$(git -C "$wt" status --porcelain 2>/dev/null)" ] || { echo "the local copy has uncommitted changes"; return 1; }
  agent_quiet "$id" || return 1
  secs=$(step_secs 60) || { echo "the tick ran out of time"; return 1; }
  crew=$(FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE fm_run_timed "$secs" "$CREW_STATE_BIN" "$id" 2>/dev/null | head -1 || true)
  case "$crew" in
    'state: done '*|'state: paused '*) ;;
    *) echo "the worker has not finished at a ready report (${crew:-crew state unreadable})"; return 1 ;;
  esac
}

# Durable Treehouse lease for a pool slot; prints yes when taken, no when the
# copy is not a Treehouse slot, and fails when a slot cannot be leased.
slot_lease() {  # <id>
  local id=$1 meta project wt slot_dir pool slot leased holder secs
  local -a root=()
  meta="$STATE/$id.meta"
  project=$(fm_meta_get "$meta" project)
  wt=$(fm_meta_get "$meta" worktree)
  if [ -z "$project" ] || ! fm_treehouse_pool_slot "$project" "$wt"; then
    printf 'no\n'
    return 0
  fi
  # treehouse lease names a slot, resolved against the pool of the repository
  # it runs in, so a pool under a non-default root (<root>/.treehouse/<pool>)
  # is addressed through that root; the printed path is verified either way.
  slot_dir=$(dirname "$(CDPATH='' cd -- "$wt" && pwd -P)")
  slot=$(basename "$slot_dir")
  pool=$(dirname "$slot_dir")
  [ "$(basename "$(dirname "$pool")")" != .treehouse ] || root=(--root "$(dirname "$(dirname "$pool")")")
  # A lane parked before and relaunched since still holds its lease, which
  # treehouse lease refuses to take again, so this task's own lease counts.
  secs=$(step_secs 60) || return 1
  holder=$( (cd "$project" && fm_run_timed "$secs" treehouse status --json "${root[@]}") 2>/dev/null \
    | jq -r --arg p "$(CDPATH='' cd -- "$wt" && pwd -P)" \
      '[.[] | select(.status == "leased" and .path == $p) | .lease_holder] | first // empty' 2>/dev/null) || holder=
  if [ "$holder" = "$id" ]; then
    printf 'yes\n'
    return 0
  fi
  secs=$(step_secs 60) || return 1
  leased=$( (cd "$project" && fm_run_timed "$secs" treehouse lease "$slot" --lease-holder "$id" "${root[@]}") 2>/dev/null) || return 1
  [ "$(CDPATH='' cd -- "$leased" 2>/dev/null && pwd -P)" = "$(CDPATH='' cd -- "$wt" && pwd -P)" ] || return 1
  printf 'yes\n'
}

cmd_park() {
  local id=${1-} mode=${2-} why result head local_head pr lease parked_at out rc=0 line inbox_lock reason label
  local wt dirty
  local -a fields
  if ! task_id_ok "$id" || [ "$#" -gt 2 ] || { [ -n "$mode" ] && [ "$mode" != --on-ci ]; }; then
    die "usage: fm-park.sh park <task-id> [--on-ci]" 2
  fi
  lock_try "$(lane_lock "$id")" || die "another park action holds $id"
  why=$(park_preflight "$id") || die "refusing to park $id: $why"
  pr=$(fm_meta_get "$STATE/$id.meta" pr)
  result=$(gate_eval "$id" "" "$mode") || die "refusing to park $id: its PR could not be read from the forge"
  if ! gate_print "$result" > "$PARK_TMP/gate" ; then
    die "refusing to park $id: $(sed 's/^unclean: //' "$PARK_TMP/gate" | paste -sd ';' - | sed 's/;/; /g')" 3
  fi
  head=$(printf '%s' "$result" | jq -r .head)
  local_head=$(git -C "$(fm_meta_get "$STATE/$id.meta" worktree)" rev-parse HEAD 2>/dev/null || true)
  [ "$local_head" = "$head" ] || die "refusing to park $id: the local copy is at ${local_head:0:12}, the PR head is ${head:0:12}"
  lease=$(slot_lease "$id") || die "refusing to park $id: its pool slot could not be leased durably"
  # Review activity after this moment relaunches the lane once it is parked.
  parked_at=$(date +%s)
  # The verdict above is already history: read the forge once more, bound to
  # the head just verified, immediately before anything is stopped.
  if ! result=$(gate_eval "$id" "$head" "$mode") || ! gate_print "$result" > "$PARK_TMP/gate"; then
    die "refusing to park $id: the re-check before stopping was not clean ($(sed 's/^unclean: //' "$PARK_TMP/gate" 2>/dev/null | paste -sd ';' - | sed 's/;/; /g'))" 3
  fi
  inbox_lock=$(fm_task_inbox_delivery_lock_path "$STATE" "$id")
  fm_task_inbox_lock_acquire "$inbox_lock" || die "refusing to park $id: its inbox delivery lock could not be acquired"
  LOCKS_HELD="$LOCKS_HELD $inbox_lock"
  # fm-send takes the same lock before writing, so no new instruction can
  # land between this inbox check and the stop.
  if ! why=$(agent_quiet "$id"); then
    die "refusing to park $id: $why"
  fi
  # Written before the stop and marked pending, so a park that dies after the
  # stop still leaves the lane watched; the next tick settles it.
  reason="on review: PR $pr clean at ${head:0:12}"
  label="PR $pr clean at ${head:0:12}"
  fields=("pr=$pr" "head=$head" "parked_at=$parked_at" "slot_leased=$lease")
  if [ "$mode" = --on-ci ]; then
    wt=$(fm_meta_get "$STATE/$id.meta" worktree)
    dirty=$(git -C "$wt" status --porcelain 2>/dev/null) ||
      die "refusing to park $id: its local copy could not be checked again"
    [ -z "$dirty" ] && [ "$(git -C "$wt" rev-parse HEAD 2>/dev/null)" = "$head" ] &&
      [ "$(fm_meta_get "$STATE/$id.meta" pr)" = "$pr" ] && [ -f "$STATE/$id.check.sh" ] ||
      die "refusing to park $id: its local copy or PR registration changed"
    fields+=("ci_down=1" "ci_check=$(printf '%s' "$result" | jq -r .ci_check)")
    reason="on CI: PR $pr at ${head:0:12} awaits a required check affected by the declared incident"
    label="$reason"
  fi
  record_write "$id" "${fields[@]}" "pending=1" \
    || die "refusing to park $id: its park record could not be written"
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" exit 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    die "refusing to park $id: the agent could not be stopped: $(printf '%s\n' "$out" | tail -1); the next tick settles its pending park record"
  fi
  record_write "$id" "${fields[@]}" \
    || die "$id: the agent was stopped but its park record could not be marked parked; the next tick settles it"
  line="paused [at=$(date +%s)]: parked $reason; agent stopped, watched by fm-park"
  status_append "$id" "$line"
  fm_parent_channel_report "$FM_HOME" "$STATE" "$line" >/dev/null 2>&1 || true
  printf 'parked %s: %s; agent stopped\n' "$id" "$label"
}

# --- resume ----------------------------------------------------------------

cmd_resume() {
  local id=${1-} trigger pr head note out rc=0 rec
  task_id_ok "$id" || die "usage: fm-park.sh resume <task-id> --trigger <text>" 2
  shift
  [ "${1-}" = --trigger ] && [ -n "${2-}" ] || die "usage: fm-park.sh resume <task-id> --trigger <text>" 2
  trigger=$2
  rec=$(record_path "$id")
  [ -f "$rec" ] || die "$id is not parked"
  lock_try "$(lane_lock "$id")" || die "another park action holds $id"
  pr=$(record_get "$id" pr)
  head=$(record_get "$id" head)
  note="$PARK_TMP/note"
  {
    printf 'The previous agent was stopped while PR %s at head %s was parked.\n' "$pr" "$head"
    printf 'You are a fresh agent relaunched in the same local copy on the same branch because: %s.\n' "$trigger"
    printf 'Read the PR and its new review activity, address it on this branch, then report again exactly as your instructions define done.\n'
  } > "$note"
  # Written before the launch, so the fresh worker's own reports always follow
  # it; while the record stays, crew state still reads the record, not this.
  if [ "$(record_get "$id" ci_down)" = 1 ]; then
    record_patch "$id" resuming 1 || die "$id: could not mark its CI park as resuming"
  fi
  status_append "$id" "working [at=$(date +%s)]: relaunched from review park: $trigger"
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$CONTROL_BIN" "$id" relaunch --note-file "$note" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    record_patch "$id" resume_error "$(date +%s)" || true
    printf 'relaunch-failed %s: PR %s (%s): %s\n' "$id" "$pr" "$trigger" "$(printf '%s\n' "$out" | tail -1)"
    return 1
  fi
  rm -f -- "$rec"
  printf 'relaunched %s: PR %s - %s\n' "$id" "$pr" "$trigger"
}

# --- land ------------------------------------------------------------------

# The wait mark of <id>'s cleanup request, or empty.
land_request_wait() {  # <id>
  [ -f "$STATE/$1.review-park-land" ] || return 0
  fm_meta_get "$STATE/$1.review-park-land" wait
}

# Rewrites <id>'s cleanup request for <pr> without a wait mark.
land_request_clear_wait() {  # <id> <pr>
  local tmp
  tmp=$(mktemp "$STATE/.review-park.XXXXXX") || return 1
  if ! { printf 'pr=%s\n' "$2" > "$tmp" && chmod 0600 "$tmp" \
    && mv -f -- "$tmp" "$STATE/$1.review-park-land"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# 0 while <id>'s cleanup request waits on a Herdr pane still in the captain's
# active tab, so the tick leaves it for a later sweep.
land_waits_on_captain_tab() {  # <id>
  local meta="$STATE/$1.meta"
  [ "$(land_request_wait "$1")" = captain-tab ] || return 1
  [ "$(fm_backend_of_meta "$meta")" = herdr ] || return 1
  fm_backend_source herdr || return 1
  fm_backend_herdr_pane_in_captain_active_tab \
    "$(fm_meta_get "$meta" herdr_session)" "$(fm_meta_get "$meta" herdr_pane_id)"
}

# Parked lanes always clean up; other lanes require explicit home opt-in.
land_eligible() {  # <id>
  [ -e "$(record_path "$1")" ] || [ -e "$CONFIG/auto-land" ]
}

cmd_land() {
  local id=${1-} eligible=0 detach=0 queue=0 wait='' pr out rc=0 why tmp
  task_id_ok "$id" || die "usage: fm-park.sh land <task-id> [--if-eligible] [--detach] [--queue [--after-captain-tab]]" 2
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --if-eligible) eligible=1 ;;
      --detach) detach=1 ;;
      --queue) queue=1 ;;
      --after-captain-tab) wait='wait=captain-tab' ;;
      *) die "usage: fm-park.sh land <task-id> [--if-eligible] [--detach] [--queue [--after-captain-tab]]" 2 ;;
    esac
    shift
  done
  [ -z "$wait" ] || { [ "$queue" = 1 ] && [ "$detach" = 0 ]; } \
    || die "usage: --after-captain-tab only marks a --queue request" 2
  [ "$eligible" = 0 ] || land_eligible "$id" || return 0
  [ -f "$STATE/$id.meta" ] || return 0
  if [ "$queue" = 1 ] || [ "$detach" = 1 ]; then
    tmp=$(mktemp "$STATE/.review-park.XXXXXX") || die "cannot create cleanup request"
    if ! { printf 'pr=%s\n' "$(fm_meta_get "$STATE/$id.meta" pr)" > "$tmp" \
      && { [ -z "$wait" ] || printf '%s\n' "$wait" >> "$tmp"; } && chmod 0600 "$tmp" \
      && mv -f -- "$tmp" "$STATE/$id.review-park-land"; }; then
      rm -f -- "$tmp"
      die "cannot publish cleanup request"
    fi
    [ "$detach" = 1 ] || return 0
    action_start "$id" land
    printf 'automatic cleanup started\n'
    return 0
  fi
  pr=$(fm_meta_get "$STATE/$id.meta" pr)
  # A park or relaunch under way finishes first; each is bounded by the same
  # backstop, so this wait is too.
  if ! fm_lock_acquire_wait_max "$(lane_lock "$id")" "$ACTION_SECS"; then
    printf 'cleanup-refused %s: PR %s merged; another park action still holds the lane\n' "$id" "$pr"
    return 1
  fi
  LOCKS_HELD="$LOCKS_HELD $(lane_lock "$id")"
  [ -f "$STATE/$id.meta" ] || return 0
  pr=$(fm_meta_get "$STATE/$id.meta" pr)
  if [ -e "$STATE/$id.review-park-land" ] \
    && [ "$(fm_meta_get "$STATE/$id.review-park-land" pr)" != "$pr" ]; then
    rm -f -- "$STATE/$id.review-park-land"
    return 0
  fi
  if [ "$(land_request_wait "$id")" = captain-tab ]; then
    land_request_clear_wait "$id" "$pr" || die "cannot update cleanup request"
  fi
  out=$(FM_HOME=$FM_HOME fm_run_timed "$ACTION_SECS" "$TEARDOWN_BIN" "$id" 2>&1) || rc=$?
  case "$rc" in
    0) printf 'cleaned up %s: PR %s merged; lane torn down and its working copy returned\n' "$id" "$pr" ;;
    4)
      printf 'cleaned up %s: PR %s merged; lane torn down, but its returned pool slot was lost\n' "$id" "$pr"
      printf '%s\n' "$out" | grep -E '^(warning: treehouse return left pool slot |  )' || true
      ;;
    *)
      # Teardown queued its own retry for a pane in the captain's active tab.
      [ "$(land_request_wait "$id")" != captain-tab ] || return 1
      why=$(printf '%s\n' "$out" | grep -m1 -E 'REFUSED|^error|refus' || printf '%s\n' "$out" | tail -1)
      printf 'cleanup-refused %s: PR %s merged; automatic cleanup refused: %s\n' "$id" "$pr" "$why"
      return 1
      ;;
  esac
}

# --- detached action -------------------------------------------------------

cmd_run() {
  local id=${1-} verb=${2-} out
  task_id_ok "$id" || die "usage: fm-park.sh run <task-id> park|resume|land [<args>...]" 2
  case "$verb" in park|resume|land) ;; *) die "usage: fm-park.sh run <task-id> park|resume|land [<args>...]" 2 ;; esac
  shift 2
  out=$( LOCKS_HELD=; trap release_locks EXIT; "cmd_$verb" "$id" "$@" 2>/dev/null ) || true
  if [ -n "$out" ]; then
    case "$out" in *"another lifecycle action is already running"*|*"another park action still holds"*) return 0 ;; esac
    report_write "$id" "$out" || return 1
    [ "$verb" != land ] || rm -f -- "$STATE/$id.review-park-land"
  elif [ "$verb" = land ] && [ ! -e "$STATE/$id.meta" ]; then
    rm -f -- "$STATE/$id.review-park-land"
  fi
}

# --- tick ------------------------------------------------------------------

# Prints a close once; the tick writes the marker after recording the wake.
closed_once() {  # <id> <pr>
  [ ! -e "$STATE/.review-park-closed-$1" ] || return 0
  printf 'closed %s: PR %s was closed without merging; the lane needs a decision\n' "$1" "$2"
}

watch_parked() {  # <id>
  local id=$1 pr head parked snap result state triggers check outage='' ci_park=false
  ! lane_busy "$id" || return 0
  if [ -n "$(record_get "$id" pending)" ]; then
    ( LOCKS_HELD=; trap release_locks EXIT; settle_pending "$id" ) || true
    # Relaunching replaces the agent, so wait until the stop is confirmed.
    [ -e "$(record_path "$id")" ] && [ -z "$(record_get "$id" pending)" ] || return 0
  fi
  [ -z "$(record_get "$id" resume_error)" ] || return 0
  pr=$(record_get "$id" pr)
  head=$(record_get "$id" head)
  parked=$(record_get "$id" parked_at)
  case "$parked" in ''|*[!0-9]*) return 0 ;; esac
  check=$(record_get "$id" ci_check)
  if [ -n "$check" ]; then
    ci_park=true
    outage=$(outage_for_meta "$STATE/$id.meta") || return 0
    snap=$(snapshot "$pr" --required) || return 0
  else
    snap=$(snapshot "$pr") || return 0
  fi
  result=$(printf '%s' "$snap" | jq -c --arg head "$head" --argjson parked "$parked" \
    --arg checks "$outage" --argjson ci_park "$ci_park" \
    '($checks | split("\n") | map(select(length > 0))) as $outage | '"$TRIGGER_PROGRAM") || return 0
  state=$(printf '%s' "$result" | jq -r .state)
  case "$state" in
    merged) return 0 ;;
    closed) closed_once "$id" "$pr"; return 0 ;;
  esac
  triggers=$(printf '%s' "$result" | jq -r '.triggers | join("; ")')
  if [ -n "$triggers" ]; then
    action_start "$id" resume --trigger "$triggers"
  elif [ "$ci_park" = true ] && [ "$(printf '%s' "$result" | jq -r .recovered)" = true ]; then
    (
      LOCKS_HELD=
      trap release_locks EXIT
      lock_try "$(lane_lock "$id")" || exit 0
      [ "$(record_get "$id" head)" = "$head" ] &&
        [ "$(record_get "$id" pr)" = "$pr" ] &&
        [ "$(record_get "$id" parked_at)" = "$parked" ] &&
        [ -z "$(record_get "$id" resume_error)" ] || exit 0
      record_patch "$id" ci_check
    ) || true
  fi
}

watch_unparked() {  # <id>
  local id=$1 meta pr snap state result outage='' idle_secs
  meta="$STATE/$id.meta"
  [ "$(fm_meta_get "$meta" kind)" != secondmate ] || return 0
  pr=$(fm_meta_get "$meta" pr)
  [ -n "$pr" ] && [ -f "$STATE/$id.check.sh" ] || return 0
  [ ! -e "$(record_path "$id")" ] || return 0
  if [ -e "$CONFIG/ci-down-projects" ]; then
    outage=$(outage_for_meta "$meta") || return 0
  fi
  if [ -n "$outage" ]; then
    snap=$(snapshot "$pr" --required) || return 0
  elif [ -e "$CONFIG/park-on-review" ] || [ -e "$CONFIG/auto-land" ]; then
    snap=$(snapshot "$pr") || return 0
  else
    return 0
  fi
  state=$(printf '%s' "$snap" | jq -r .state)
  [ "$state" != closed ] || { closed_once "$id" "$pr"; return 0; }
  [ "$state" = open ] && { [ -n "$outage" ] || [ -e "$CONFIG/park-on-review" ]; } || return 0
  ! lane_busy "$id" || return 0
  idle_secs=$(step_secs "$READ_SECS") || return 0
  fm_run_timed "$idle_secs" "$SCRIPT_DIR/fm-park.sh" idle-check "$id" >/dev/null 2>&1 || return 0
  if [ -n "$outage" ]; then
    result=$(evaluate_snapshot "$snap" "" --on-ci "$outage") || return 0
    if [ "$(printf '%s' "$result" | jq -r .clean)" = true ]; then
      action_start "$id" park --on-ci
      return 0
    fi
  fi
  [ -e "$CONFIG/park-on-review" ] || return 0
  result=$(evaluate_snapshot "$snap" "") || return 0
  [ "$(printf '%s' "$result" | jq -r .clean)" = true ] || return 0
  action_start "$id" park
}

# A pending record stays watched while its agent stop may still be in flight.
# Confirmed dead is promoted to parked; confirmed alive after the stop bound is dropped.
settle_pending() {  # <id>
  local id=$1 meta secs alive parked_at
  lock_try "$(lane_lock "$id")" || return 0
  [ -n "$(record_get "$id" pending)" ] || return 0
  meta="$STATE/$id.meta"
  secs=$(step_secs "$READ_SECS") || return 0
  # shellcheck disable=SC2016  # The inner script expands after bash -c receives positional args.
  alive=$(fm_run_timed "$secs" bash -c '. "$1"; fm_backend_agent_alive "$2" "$3"' _ \
    "$SCRIPT_DIR/fm-backend.sh" "$(fm_backend_of_meta "$meta")" "$(fm_backend_target_of_meta "$meta")" 2>/dev/null) || true
  case "$alive" in
    dead)
      record_patch "$id" pending ;;
    alive)
      parked_at=$(record_get "$id" parked_at)
      [[ "$parked_at" =~ ^[0-9]+$ ]] || return 0
      [ "$(( $(date +%s) - parked_at ))" -ge "$ACTION_SECS" ] && rm -f -- "$(record_path "$id")" ;;
  esac
}

# visit_lanes <cursor> <visit> <id>... runs <visit> on each lane, starting at
# the lane saved in <cursor> and wrapping around. When the tick runs out of time
# it saves the next lane there, so a slow early lane cannot starve later ones.
visit_lanes() {  # <cursor> <visit> <id>...
  local cursor=$1 visit=$2 start id
  local -a first=() rest=()
  shift 2
  start=$(cat "$cursor" 2>/dev/null || true)
  for id in "$@"; do
    if [[ "$id" < "$start" ]]; then rest+=("$id"); else first+=("$id"); fi
  done
  for id in ${first[@]+"${first[@]}"} ${rest[@]+"${rest[@]}"}; do
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then
      printf '%s\n' "$id" > "$cursor"
      return 1
    fi
    "$visit" "$id"
  done
  rm -f -- "$cursor"
}

cmd_tick() {
  local rec id meta any=0
  local -a parked=() unparked=()
  for rec in "$STATE"/*.review-park "$STATE"/*.review-park-land "$STATE"/.review-park-report-*; do [ -e "$rec" ] && any=1 && break; done
  [ "$any" = 1 ] || [ -e "$CONFIG/park-on-review" ] || [ -e "$CONFIG/auto-land" ] ||
    [ -e "$CONFIG/ci-down-projects" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  lock_try "$STATE/.review-park-tick.lock" || return 0
  DEADLINE=$(( $(date +%s) + TICK_SECS ))
  local lines='' line
  local -a reports=()
  for rec in "$STATE"/.review-park-report-*; do
    [ -f "$rec" ] || continue
    reports+=("$rec")
    lines+=$(cat -- "$rec")$'\n'
  done
  for rec in "$STATE"/*.review-park-land; do
    [ -e "$rec" ] || continue
    id=$(basename "$rec" .review-park-land)
    fm_pr_task_id_valid "$id" && [ -f "$STATE/$id.meta" ] || { rm -f -- "$rec"; continue; }
    ! land_waits_on_captain_tab "$id" || continue
    lane_busy "$id" || action_start "$id" land
  done
  for rec in "$STATE"/*.review-park; do
    [ -e "$rec" ] || continue
    id=$(basename "$rec" .review-park)
    fm_pr_task_id_valid "$id" && [ -f "$STATE/$id.meta" ] || continue
    parked+=("$id")
  done
  # Reserve half the tick for unparked lanes; parked forge reads cannot starve them.
  local full_deadline=$DEADLINE
  DEADLINE=$(( $(date +%s) + (TICK_SECS + 1) / 2 ))
  lines+=$(visit_lanes "$STATE/.review-park-tick-next" watch_parked ${parked[@]+"${parked[@]}"})$'\n' || true
  DEADLINE=$full_deadline
  if [ -e "$CONFIG/park-on-review" ] || [ -e "$CONFIG/auto-land" ] || [ -e "$CONFIG/ci-down-projects" ]; then
    for meta in "$STATE"/*.meta; do
      [ -e "$meta" ] || continue
      id=$(basename "$meta" .meta)
      fm_pr_task_id_valid "$id" || continue
      unparked+=("$id")
    done
    lines+=$(visit_lanes "$STATE/.review-park-tick-next-unparked" watch_unparked ${unparked[@]+"${unparked[@]}"})$'\n' || true
  fi
  lines=$(printf '%s' "$lines" | grep -v '^$') || return 0
  fm_wake_append check park-on-review "check: park-on-review: $(printf '%s\n' "$lines" | paste -sd ';' - | sed 's/;/; /g')" || return 0
  rm -f -- ${reports[@]+"${reports[@]}"}
  while IFS= read -r line; do
    case "$line" in "closed "*:*) line=${line#closed }; : > "$STATE/.review-park-closed-${line%%:*}" ;; esac
  done <<< "$lines"
  printf '%s\n' "$lines"
}

cmd_list() {
  local rec id
  for rec in "$STATE"/*.review-park; do
    [ -e "$rec" ] || continue
    id=$(basename "$rec" .review-park)
    printf '%s\tPR %s\thead %s\tparked %s%s\n' "$id" "$(record_get "$id" pr)" \
      "$(record_get "$id" head | cut -c1-12)" \
      "$(date -u -r "$(record_get "$id" parked_at)" +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -d "@$(record_get "$id" parked_at)" +%Y-%m-%dT%H:%MZ 2>/dev/null || record_get "$id" parked_at)" \
      "$([ -z "$(record_get "$id" pending)" ] || printf '\tparking; stop not yet confirmed')$([ -z "$(record_get "$id" resume_error)" ] || printf '\trelaunch failed; run fm-park.sh resume by hand')"
  done
}

case "${1:-}" in
  idle-check) shift; agent_idle "${1:?}" ;;
  -h|--help) usage ;;
  gate) shift; cmd_gate "$@" ;;
  park) shift; cmd_park "$@" ;;
  resume) shift; cmd_resume "$@" ;;
  land) shift; cmd_land "$@" ;;
  tick) cmd_tick ;;
  list) cmd_list ;;
  run) shift; cmd_run "$@" ;;
  *) usage >&2; exit 2 ;;
esac
