#!/usr/bin/env bash
# Behavior tests for a captain hold's optional if-unanswered default and
# deadline: bin/fm-captain-hold.sh records them on the hold, and the fleet and
# bearings snapshots carry them with deadline calls listed first, soonest first.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BEARINGS="$ROOT/bin/fm-bearings-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-captain-hold-annotations)
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

run_captain() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_CAPTAIN_HOLD_NOW=2026-10-20T12:00:00Z \
    "$ROOT/bin/fm-captain-hold.sh" "$@"
}

run_bearings() {  # <home>
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_BEARINGS_NOW=2026-10-20T12:00:00Z \
    "$BEARINGS" --json
}

run_home_summary() {  # <home>
  PATH="$1/fakebin:$PATH" FM_HOME="$1" FM_SNAPSHOT_NOW=2026-10-20T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --secondmate-home-summary
}

tasks_in() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  (cd "$home" && tasks-axi "$@")
}

hold_three_calls() {  # <home>
  run_captain "$1" hold sample-plain-call --title "Pick a color" --repo sample \
    --reason "captain picks a color" >/dev/null || fail "the plain hold failed"
  run_captain "$1" hold sample-notice-call --title "Renew the contract" --repo sample \
    --reason "captain decides whether to renew" --deadline 2026-11-02 \
    --if-unanswered "Nothing is sent; the fleet keeps working on other things." >/dev/null \
    || fail "the date-deadline hold failed"
  run_captain "$1" hold sample-agenda-call --title "Post the agenda" --repo sample \
    --reason "captain approves the agenda text" --deadline 2026-10-20T23:30Z \
    --if-unanswered "Nothing is posted; the fleet waits." >/dev/null \
    || fail "the timed-deadline hold failed"
}

test_hold_records_the_default_and_deadline() {
  local home show
  home=$(make_home records)
  hold_three_calls "$home"
  show=$(tasks_in "$home" show sample-notice-call --full)
  assert_contains "$show" "Captain hold if unanswered: Nothing is sent; the fleet keeps working on other things." \
    "the hold did not record its if-unanswered default"
  assert_contains "$show" "Captain hold deadline: 2026-11-02" "the hold did not record its deadline"
  show=$(tasks_in "$home" show sample-plain-call --full)
  assert_not_contains "$show" "Captain hold deadline:" "a hold given no deadline recorded one"
  pass "a hold records its if-unanswered default and deadline only when given"
}

test_bearings_lists_deadline_calls_first_soonest_first() {
  local home out
  home=$(make_home ordering)
  hold_three_calls "$home"
  out=$(run_bearings "$home") || fail "bearings failed: $out"
  printf '%s' "$out" | jq -e '
    [.decisions_open[] | {key, deadline, if_unanswered}] == [
      {key:"sample-agenda-call", deadline:"2026-10-20T23:30Z", if_unanswered:"Nothing is posted; the fleet waits."},
      {key:"sample-notice-call", deadline:"2026-11-02",
       if_unanswered:"Nothing is sent; the fleet keeps working on other things."},
      {key:"sample-plain-call", deadline:null, if_unanswered:null}]
  ' >/dev/null || fail "decisions_open was not deadline-first with its defaults: $out"
  pass "bearings lists deadline calls first, soonest first, each keyed by its short name"
}

test_secondmate_summary_carries_the_fields_deadline_first() {
  local home out
  home=$(make_home summary)
  hold_three_calls "$home"
  out=$(run_home_summary "$home") || fail "the home summary failed: $out"
  printf '%s' "$out" | jq -e '
    [.decisions_open[] | {id, hold_deadline}] == [
      {id:"sample-agenda-call", hold_deadline:"2026-10-20T23:30Z"},
      {id:"sample-notice-call", hold_deadline:"2026-11-02"},
      {id:"sample-plain-call", hold_deadline:null}]
    and .decisions_open[0].hold_if_unanswered == "Nothing is posted; the fleet waits."
  ' >/dev/null || fail "the home summary did not carry the fields deadline-first: $out"
  pass "a secondmate home summary carries each hold's default and deadline, deadline-first"
}

test_invalid_fields_refuse_before_holding() {
  local home value show
  home=$(make_home invalid)
  for value in tonight 2026-02-30 2026-10-20T24:00Z 2026-10-20T19:30:00Z; do
    if run_captain "$home" hold sample-bad-call --title "Bad call" --repo sample \
      --reason "captain decides" --deadline "$value" >/dev/null 2>&1; then
      fail "an invalid deadline was accepted: $value"
    fi
  done
  if run_captain "$home" hold sample-bad-call --title "Bad call" --repo sample \
    --reason "captain decides" --if-unanswered "$(printf 'two\nlines')" >/dev/null 2>&1; then
    fail "a multi-line if-unanswered default was accepted"
  fi
  show=$(tasks_in "$home" show sample-bad-call --full 2>&1) || true
  assert_not_contains "$show" "hold_kind: captain" "a refused hold still held the task"
  pass "an invalid deadline or default refuses before anything is held"
}

test_repeat_hold_keeps_fields_and_none_clears_the_deadline() {
  local home show
  home=$(make_home repeat)
  hold_three_calls "$home"
  run_captain "$home" hold sample-notice-call --reason "captain decides whether to renew" >/dev/null \
    || fail "the repeat hold failed"
  show=$(tasks_in "$home" show sample-notice-call --full)
  assert_contains "$show" "Captain hold deadline: 2026-11-02" "a repeat hold dropped the deadline"
  assert_contains "$show" "Captain hold if unanswered: Nothing is sent" "a repeat hold dropped the default"
  run_captain "$home" hold sample-notice-call --reason "captain decides whether to renew" \
    --deadline none >/dev/null || fail "the clearing hold failed"
  show=$(tasks_in "$home" show sample-notice-call --full)
  assert_not_contains "$show" "Captain hold deadline:" "--deadline none did not clear the deadline"
  assert_contains "$show" "Captain hold if unanswered: Nothing is sent" "clearing the deadline dropped the default"
  pass "a repeat hold keeps its fields and --deadline none clears only the deadline"
}

test_a_new_lifecycle_starts_without_the_old_fields() {
  local home out
  home=$(make_home lifecycle)
  hold_three_calls "$home"
  printf 'renew it\n' > "$home/renew.txt"
  run_captain "$home" answer sample-notice-call --decision-file "$home/renew.txt" --release >/dev/null \
    || fail "the release failed"
  run_captain "$home" hold sample-notice-call --reason "captain picks the renewal term" >/dev/null \
    || fail "the second-lifecycle hold failed"
  out=$(run_bearings "$home") || fail "bearings failed: $out"
  printf '%s' "$out" | jq -e '
    [.decisions_open[] | select(.key == "sample-notice-call")][0]
    | .deadline == null and .if_unanswered == null
  ' >/dev/null || fail "a new hold lifecycle inherited the answered lifecycle's fields: $out"
  pass "a new hold lifecycle never reads the answered lifecycle's default or deadline"
}

# A combined hold keeps the local presentation fields while upstream publishes
# a changed origin only after the backend accepts the hold.
test_origin_reassociation_preserves_annotations_and_refusal_restores_them() {
  local home shown
  home=$(make_home origin-annotations)
  run_captain "$home" hold sample-linked-call --title "Linked call" --reason "Choose for A" \
    --origin origin-a --deadline 2026-11-02 --if-unanswered "Keep waiting." >/dev/null \
    || fail "could not establish the annotated origin hold"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = hold ] && [ "${2:-}" != --help ] && [ -f "$FM_HOME/refuse-hold" ]; then
  "$REAL_TASKS_AXI" show "$2" --full > "$FM_HOME/at-refusal"
  exit 9
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  : > "$home/refuse-hold"
  if run_captain "$home" hold sample-linked-call --reason "Choose for B" --origin origin-b \
    --deadline 2026-12-01 --if-unanswered "Wait for B." > "$home/refusal.out" 2>&1; then
    fail "a refused backend hold succeeded"
  fi
  shown=$(cat "$home/at-refusal")
  assert_contains "$shown" "Captain hold origin: origin-a" "origin changed before backend success"
  assert_not_contains "$shown" "Captain hold origin: origin-b" "refused backend saw the new origin"
  shown=$(tasks_in "$home" show sample-linked-call --full)
  assert_contains "$shown" "Captain hold deadline: 2026-11-02" "refusal did not restore the deadline"
  assert_contains "$shown" "Captain hold if unanswered: Keep waiting." "refusal did not restore the default"
  assert_not_contains "$shown" "Captain hold origin: origin-b" "refusal published the new origin"
  rm "$home/refuse-hold"
  run_captain "$home" hold sample-linked-call --reason "Choose for B" --origin origin-b >/dev/null \
    || fail "the reassociation retry failed"
  shown=$(tasks_in "$home" show sample-linked-call --full)
  assert_contains "$shown" "Captain hold origin: origin-b" "retry did not publish the new origin"
  shown=$(run_bearings "$home") || fail "bearings failed after origin reassociation"
  printf '%s' "$shown" | jq -e '
    [.decisions_open[] | select(.key == "sample-linked-call")][0]
    | .deadline == "2026-11-02" and .if_unanswered == "Keep waiting."
  ' >/dev/null || fail "reassociation hid the annotations from bearings: $shown"
  pass "annotated holds restore fields on refusal and retain them after origin publication"
}

test_hold_records_the_default_and_deadline
test_bearings_lists_deadline_calls_first_soonest_first
test_secondmate_summary_carries_the_fields_deadline_first
test_invalid_fields_refuse_before_holding
test_repeat_hold_keeps_fields_and_none_clears_the_deadline
test_a_new_lifecycle_starts_without_the_old_fields

test_origin_reassociation_preserves_annotations_and_refusal_restores_them
