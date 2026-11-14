#!/usr/bin/env bash
# Non-T3 inbox steering retains the recorded metadata's activity verdict,
# including partial records that still identify a terminal but lack a target.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-inbox-meta)
mkdir -p "$TMP_ROOT/state" "$TMP_ROOT/config"

FM_HOME="$TMP_ROOT" FM_STATE_OVERRIDE="$TMP_ROOT/state" \
  FM_BUSY_REGEX=BUSYTOKEN bash -eu -c '
  . "$1/bin/fm-watch.sh"
  meta="$STATE/worker.meta"
  printf "terminal=lab:fm-worker\nharness=grok\nkind=ship\n" > "$meta"

  verdict=$(fm_busy_classify_meta "$meta" worker "$STATE" "BUSYTOKEN active")
  [ "$verdict" = "unknown no-target" ]
  # The terminal and rendered busy token alone would classify busy.
  fm_busy_is_busy tmux lab:fm-worker grok worker "$STATE" "BUSYTOKEN active"
  if inbox_steer_busy lab:fm-worker tmux worker "BUSYTOKEN active"; then
    echo "missing metadata target incorrectly deferred non-T3 steering" >&2
    exit 1
  fi

  printf "window=lab:fm-worker\n" >> "$meta"
  inbox_steer_busy lab:fm-worker tmux worker "BUSYTOKEN active"
  if inbox_steer_busy lab:fm-worker tmux worker "quiet output"; then
    echo "idle non-T3 metadata incorrectly deferred steering" >&2
    exit 1
  fi
' _ "$ROOT"

pass "non-T3 inbox guard preserves no-target uncertainty and recorded busy/idle verdicts"

# Exercise delivery policy independently of vendor busy glyphs: only the
# attributed validation predicate is stubbed, while inbox bookkeeping is real.
FM_HOME="$TMP_ROOT" FM_STATE_OVERRIDE="$TMP_ROOT/state" bash -eu -c '
  . "$1/bin/fm-watch.sh"
  task=validating
  mkdir -p "$STATE/$task.inbox/handled"
  fixture_rec="$STATE/$task.inbox/001.msg"
  printf "pending instruction\n" > "$fixture_rec"
  fm_task_inbox_due_action() { printf "ring %s" "$fixture_rec"; }
  window_backend() { printf tmux; }
  fm_backend_agent_state() { printf running; }
  window_label() { printf worker; }
  watcher_capture() { WATCHER_CAPTURE=busy; }
  inbox_steer_busy() { return 0; }
  crew_run_is_validating() { [ "$validating" = 1 ]; }
  fm_wake_append() { printf "%s\n" "$*" >> "$STATE/alerts"; }
  wake() { :; }
  validating=1
  for n in 1 2 3 4; do inbox_steer_check lab:worker "$task"; done
  [ ! -f "$STATE/alerts" ]
  [ -f "$fixture_rec" ]
  [ ! -f "$STATE/$task.inbox/.busy-state" ]
  validating=0
  inbox_steer_check lab:worker "$task"
  inbox_steer_check lab:worker "$task"
  test -s "$STATE/alerts"
  test -f "$fixture_rec"
' _ "$ROOT"
pass "own active validation defers busy doorbells without spending escalation budget; other busy work escalates"
