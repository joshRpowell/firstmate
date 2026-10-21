#!/usr/bin/env bash
# fm-standing-calls.sh - the review record of calls made on a standing captain approval.
#
# When firstmate or a secondmate acts under a standing captain approval instead
# of a fresh captain word - for example merging a green docs-only PR under a
# project's standing merge rule - the call is recorded here so the captain can
# review it after the fact and reopen it. This record grants no authority: it
# never decides, merges, reverts, or sends anything, and recording a call is not
# what made the call allowed. Whether a standing approval covers an action is
# decided where that action is taken, under AGENTS.md's ordinary rules.
#
# Usage:
#   fm-standing-calls.sh record --rule <rule> --what <what> [--task <task-id>] \
#     [--url <https-url>] [--repo <repo>]
#   fm-standing-calls.sh list [--json] [--all] [--limit <n>]
#   fm-standing-calls.sh reviewed <call-id> [--note <text>]
#   fm-standing-calls.sh reopen <call-id> [--note <text>]
#
# The record is one append-only JSON line per event in this home's
# data/standing-calls.jsonl, schema fm-standing-call.v1. `record` appends a
# `call` event with a fresh stable short id (sc-YYYYMMDD-xxxx) and prints that
# id; --rule names the standing approval in a few words and --what says what was
# done, each one line. `reviewed` appends the captain's after-the-fact
# acceptance, with any words the captain gave as --note. `reopen` puts the call
# back in front of the captain: it holds a captain task under the call's own id
# through bin/fm-captain-hold.sh, whose default if unanswered is that the call
# stands as made, and appends a `reopened` event only after that hold
# succeeded. What to do about a reopened call is then the captain's answer to
# that task, under the ordinary authority rules. A call already reviewed or
# reopened refuses a second close, except that repeating the same close is an
# idempotent success.
#
# `list` prints the calls still awaiting review, oldest first, as tab-separated
# id, recorded-at, rule, what, and url; --all adds closed calls with a status
# column. --json prints {schema:"fm-standing-calls.v1", open_count, calls[],
# malformed} where calls[] holds at most --limit of those rows (default 20), so
# bin/fm-fleet-snapshot.sh can publish it. A line that is not a valid event is
# counted in `malformed` and otherwise ignored, so one bad line never hides the
# rest. A home with no record lists nothing.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
RECORD="$DATA/standing-calls.jsonl"
SCHEMA=fm-standing-call.v1

LOCK=
LOCK_HELD=0
cleanup() {
  if [ "$LOCK_HELD" = 1 ]; then
    fm_lock_release "$LOCK" || true
    LOCK_HELD=0
  fi
}
trap cleanup EXIT

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-standing-calls: %s\n' "$*" >&2
  exit 1
}

command -v jq >/dev/null 2>&1 || fail "jq is required"

one_line() {  # <label> <value> <max>
  [ -n "$2" ] || fail "$1 must not be empty"
  case "$2" in
    *$'\n'*|*$'\r'*) fail "$1 must be one line" ;;
  esac
  [ "${#2}" -le "$3" ] || fail "$1 must be at most $3 characters"
}

# Sourced only here because the wake library creates state/ on load, and a
# read-only `list` must never create operational state.
lock() {
  # shellcheck source=bin/fm-wake-lib.sh
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  mkdir -p "$STATE" "$DATA"
  LOCK="$STATE/.standing-calls.lock"
  fm_lock_acquire_wait "$LOCK"
  LOCK_HELD=1
}

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Every valid event, in record order; malformed lines are dropped here and
# counted by fold_events.
events() {
  [ -f "$RECORD" ] || return 0
  jq -c -R --arg schema "$SCHEMA" '
    (try fromjson catch null)
    | select(type == "object" and .schema == $schema
             and (.id | type == "string" and test("^sc-[0-9]{8}-[0-9a-f]{4}$"))
             and (.event == "call" or .event == "reviewed" or .event == "reopened"))' "$RECORD"
}

malformed_count() {
  [ -f "$RECORD" ] || { printf '0\n'; return 0; }
  jq -R --arg schema "$SCHEMA" '
    (try fromjson catch null)
    | if type == "object" and .schema == $schema
         and (.id | type == "string" and test("^sc-[0-9]{8}-[0-9a-f]{4}$"))
         and (.event == "call" or .event == "reviewed" or .event == "reopened")
      then 0 else 1 end' "$RECORD" | awk '{ n += $1 } END { print n + 0 }'
}

# One row per recorded call, carrying its first close event as status.
fold_events() {
  events | jq -s '
    reduce .[] as $e ({order:[], calls:{}};
      if $e.event == "call" then
        if .calls[$e.id] == null then
          .order += [$e.id] | .calls[$e.id] = ($e | del(.schema, .event) + {status:"open"})
        else . end
      elif .calls[$e.id] != null and .calls[$e.id].status == "open" then
        .calls[$e.id] += {status:$e.event, closed_at:$e.at, note:($e.note // null),
                          hold:($e.hold // null)}
      else . end)
    | [.order[] as $id | .calls[$id]]'
}

call_row() {  # <call-id>; prints the folded row or nothing
  fold_events | jq -c --arg id "$1" '.[] | select(.id == $id)'
}

append() {  # <json-object>
  printf '%s\n' "$1" >> "$RECORD" || fail "could not append to $RECORD"
}

command_record() {
  local rule='' what='' task='' url='' repo='' id at i
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --rule) shift; rule=${1:-} ;;
      --what) shift; what=${1:-} ;;
      --task) shift; task=${1:-} ;;
      --url) shift; url=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  one_line --rule "$rule" 120
  one_line --what "$what" 200
  if [ -n "$task" ]; then
    case "$task" in *[!A-Za-z0-9._-]*) fail "--task must be a task id: $task" ;; esac
  fi
  if [ -n "$url" ]; then
    [[ $url =~ ^https://[^[:space:]]+$ ]] || fail "--url must be a full https:// URL: $url"
  fi
  if [ -n "$repo" ]; then
    case "$repo" in *[!A-Za-z0-9._-]*) fail "--repo must be a repository name: $repo" ;; esac
  fi
  lock
  at=$(now)
  for i in 1 2 3 4 5 6 7 8; do
    id="sc-$(date -u +%Y%m%d)-$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
    [ -z "$(call_row "$id")" ] && break
    id=
  done
  [ -n "$id" ] || fail "could not mint a unique call id"
  append "$(jq -cn --arg schema "$SCHEMA" --arg id "$id" --arg at "$at" --arg rule "$rule" \
    --arg what "$what" --arg task "$task" --arg url "$url" --arg repo "$repo" '
    {schema:$schema, event:"call", id:$id, at:$at, rule:$rule, what:$what,
     task:(if $task == "" then null else $task end),
     url:(if $url == "" then null else $url end),
     repo:(if $repo == "" then null else $repo end)}')"
  printf '%s\n' "$id"
}

parse_close_args() {  # <call-id> [--note <text>]; sets CLOSE_ID CLOSE_NOTE
  CLOSE_ID=${1:-}
  CLOSE_NOTE=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --note) shift; CLOSE_NOTE=${1:-}; one_line --note "$CLOSE_NOTE" 500 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  [[ $CLOSE_ID =~ ^sc-[0-9]{8}-[0-9a-f]{4}$ ]] || fail "not a standing-call id: $CLOSE_ID"
}

# Refuses an unknown call, and a call already closed another way; prints the
# row and returns 3 when this exact close was already recorded.
open_row_or_replay() {  # <call-id> <event>
  local row status
  row=$(call_row "$1")
  [ -n "$row" ] || fail "no standing call $1 is recorded in this home"
  status=$(jq -r '.status' <<< "$row")
  case "$status" in
    open) printf '%s\n' "$row"; return 0 ;;
    "$2") printf '%s\n' "$row"; return 3 ;;
    *) fail "standing call $1 is already $status" ;;
  esac
}

command_reviewed() {
  local row rc=0
  parse_close_args "$@"
  lock
  row=$(open_row_or_replay "$CLOSE_ID" reviewed) || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || exit "$rc"
  if [ "$rc" -eq 0 ]; then
    append "$(jq -cn --arg schema "$SCHEMA" --arg id "$CLOSE_ID" --arg at "$(now)" --arg note "$CLOSE_NOTE" '
      {schema:$schema, event:"reviewed", id:$id, at:$at,
       note:(if $note == "" then null else $note end)}')"
  fi
  printf 'reviewed: %s\n' "$CLOSE_ID"
}

command_reopen() {
  local row rc=0 rule what repo reason
  parse_close_args "$@"
  lock
  row=$(open_row_or_replay "$CLOSE_ID" reopened) || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || exit "$rc"
  if [ "$rc" -eq 3 ]; then
    printf 'reopened: %s\n' "$CLOSE_ID"
    return 0
  fi
  rule=$(jq -r '.rule' <<< "$row")
  what=$(jq -r '.what' <<< "$row")
  repo=$(jq -r '.repo // "firstmate"' <<< "$row")
  reason="The captain reopened a call made on the standing rule \"$rule\": $what."
  [ -z "$CLOSE_NOTE" ] || reason="$reason Captain's note: \"$CLOSE_NOTE\"."
  reason="$reason Decide whether it stands, should be undone, or the rule should change."
  "$SCRIPT_DIR/fm-captain-hold.sh" hold "$CLOSE_ID" --title "Reopened: ${what:0:100}" \
    --repo "$repo" --reason "$reason" \
    --if-unanswered "The call stands as made and nothing is undone." >/dev/null \
    || fail "could not put reopened call $CLOSE_ID in front of the captain; it stays open for review"
  append "$(jq -cn --arg schema "$SCHEMA" --arg id "$CLOSE_ID" --arg at "$(now)" --arg note "$CLOSE_NOTE" '
    {schema:$schema, event:"reopened", id:$id, at:$at, hold:$id,
     note:(if $note == "" then null else $note end)}')"
  printf 'reopened: %s\n' "$CLOSE_ID"
}

command_list() {
  local json=0 all=0 limit=20 rows
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1 ;;
      --all) all=1 ;;
      --limit) shift; limit=${1:-}
        case "$limit" in ''|*[!0-9]*|0) fail "--limit must be a positive integer" ;; esac ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  rows=$(fold_events)
  if [ "$json" = 1 ]; then
    jq -c --argjson all "$all" --argjson limit "$limit" --argjson malformed "$(malformed_count)" '
      (if $all == 1 then . else map(select(.status == "open")) end) as $rows
      | {schema:"fm-standing-calls.v1",
         open_count:(map(select(.status == "open")) | length),
         calls:$rows[:$limit], malformed:$malformed}' <<< "$rows"
    return 0
  fi
  jq -r --argjson all "$all" '
    .[] | select($all == 1 or .status == "open")
    | [.id, .at, .rule, .what, (.url // "-")] + (if $all == 1 then [.status] else [] end)
    | @tsv' <<< "$rows"
}

case "${1:-}" in
  record) shift; command_record "$@" ;;
  list) shift; command_list "$@" ;;
  reviewed) shift; command_reviewed "$@" ;;
  reopen) shift; command_reopen "$@" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
