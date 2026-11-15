#!/usr/bin/env bash
# Behavior tests for bin/fm-standing-calls.sh: the append-only review record of
# calls made on a standing captain approval, its review and reopen closes, and
# its publication through the fleet and bearings snapshots.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-standing-calls)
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

run_calls() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-standing-calls.sh" "$@"
}

run_bearings() {  # <home> [env assignments...]
  local home=$1
  shift
  env PATH="$home/fakebin:$PATH" FM_HOME="$home" "$@" "$ROOT/bin/fm-bearings-snapshot.sh" --json
}

record_docs_merge() {  # <home>
  run_calls "$1" record --rule "Trellises docs-only merge on green" \
    --what "Merged the docs-only README fix" --task sample-docs-fix \
    --url https://github.com/example/trellises/pull/7 --repo trellises
}

test_record_appends_and_list_shows_open_calls() {
  local home id out
  home=$(make_home record)
  id=$(record_docs_merge "$home") || fail "record failed"
  [[ $id =~ ^sc-[0-9]{8}-[0-9a-f]{4}$ ]] || fail "record did not print a stable call id: $id"
  [ "$(wc -l < "$home/data/standing-calls.jsonl")" -eq 1 ] || fail "record did not append exactly one line"
  out=$(run_calls "$home" list --json) || fail "list failed"
  printf '%s' "$out" | jq -e --arg id "$id" '
    .schema == "fm-standing-calls.v1" and .open_count == 1 and .malformed == 0
    and .calls[0].id == $id and .calls[0].status == "open"
    and .calls[0].url == "https://github.com/example/trellises/pull/7"
  ' >/dev/null || fail "list did not show the recorded call: $out"
  pass "record appends one call with a stable id and list shows it awaiting review"
}

test_record_refuses_unusable_fields() {
  local home
  home=$(make_home refuse)
  if run_calls "$home" record --rule "" --what "Merged" >/dev/null 2>&1; then
    fail "a call with no rule was recorded"
  fi
  if run_calls "$home" record --rule "docs on green" --what "Merged" --url http://example.com/1 >/dev/null 2>&1; then
    fail "a non-https url was recorded"
  fi
  if run_calls "$home" record --rule "docs on green" --what "$(printf 'two\nlines')" >/dev/null 2>&1; then
    fail "a multi-line what was recorded"
  fi
  assert_absent "$home/data/standing-calls.jsonl" "a refused record still wrote the file"
  pass "record refuses an empty rule, a non-https url, and multi-line text"
}

test_reviewed_closes_once_and_replays_idempotently() {
  local home id out
  home=$(make_home reviewed)
  id=$(record_docs_merge "$home") || fail "record failed"
  run_calls "$home" reviewed "$id" --note "fine" >/dev/null || fail "reviewed failed"
  run_calls "$home" reviewed "$id" >/dev/null || fail "a repeated reviewed did not replay"
  [ "$(wc -l < "$home/data/standing-calls.jsonl")" -eq 2 ] || fail "a replayed review appended again"
  if run_calls "$home" reopen "$id" >/dev/null 2>&1; then
    fail "a reviewed call was reopened as well"
  fi
  out=$(run_calls "$home" list --json --all) || fail "list --all failed"
  printf '%s' "$out" | jq -e '.open_count == 0 and .calls[0].status == "reviewed" and .calls[0].note == "fine"' \
    >/dev/null || fail "the review was not recorded: $out"
  [ -z "$(run_calls "$home" list)" ] || fail "a reviewed call still listed as open"
  pass "reviewed closes a call once, replays idempotently, and refuses a second kind of close"
}

test_reopen_puts_the_call_in_front_of_the_captain() {
  local home id show out
  home=$(make_home reopen)
  id=$(record_docs_merge "$home") || fail "record failed"
  run_calls "$home" reopen "$id" --note "not on Fridays" >/dev/null || fail "reopen failed"
  show=$(cd "$home" && tasks-axi show "$id" --full) || fail "reopen held no task"
  assert_contains "$show" "hold_kind: captain" "the reopened call is not captain-held"
  assert_contains "$show" "Captain hold if unanswered: The call stands as made and nothing is undone." \
    "the reopened call did not state its default"
  out=$(run_calls "$home" list --json --all) || fail "list --all failed"
  printf '%s' "$out" | jq -e --arg id "$id" '.calls[0].status == "reopened" and .calls[0].hold == $id' \
    >/dev/null || fail "the reopen was not recorded: $out"
  run_calls "$home" reopen "$id" >/dev/null || fail "a repeated reopen did not replay"
  pass "reopen holds a captain task under the call id with a do-nothing default"
}

test_a_failed_reopen_leaves_the_call_open() {
  local home id
  home=$(make_home reopen-fail)
  id=$(record_docs_merge "$home") || fail "record failed"
  printf '#!/usr/bin/env bash\nexit 91\n' > "$home/fakebin/tasks-axi"
  chmod +x "$home/fakebin/tasks-axi"
  if run_calls "$home" reopen "$id" >/dev/null 2>&1; then
    fail "reopen succeeded although the hold failed"
  fi
  run_calls "$home" list | grep -F "$id" >/dev/null || fail "a failed reopen closed the call"
  pass "a reopen whose hold fails leaves the call open for review"
}

test_snapshots_publish_open_calls_with_a_bound() {
  local home out
  home=$(make_home publish)
  record_docs_merge "$home" >/dev/null || fail "record failed"
  run_calls "$home" record --rule "dependabot patch merge on green" --what "Merged a patch bump" >/dev/null \
    || fail "second record failed"
  printf 'not json\n' >> "$home/data/standing-calls.jsonl"
  out=$(run_bearings "$home") || fail "bearings failed: $out"
  printf '%s' "$out" | jq -e '
    (.standing_calls | length) == 2
    and (.standing_calls[0] | .key == ("standing." + .id) and .owner == "(main)"
         and .url == "https://github.com/example/trellises/pull/7")
    and ([.omitted[].surface | select(test("standing-calls record of \\(main\\) has 1 unreadable"))] | length == 1)
  ' >/dev/null || fail "bearings did not publish the open standing calls: $out"
  out=$(run_bearings "$home" FM_SNAPSHOT_STANDING_CALLS=1) || fail "bounded bearings failed: $out"
  printf '%s' "$out" | jq -e '
    (.standing_calls | length) == 1
    and ([.omitted[].surface | select(. == "standing calls of (main) showing 1 of 2")] | length == 1)
  ' >/dev/null || fail "a bounded snapshot did not disclose the omitted call: $out"
  pass "the snapshots publish open standing calls keyed standing.<id> and disclose what they omit"
}

test_record_appends_and_list_shows_open_calls
test_record_refuses_unusable_fields
test_reviewed_closes_once_and_replays_idempotently
test_reopen_puts_the_call_in_front_of_the_captain
test_a_failed_reopen_leaves_the_call_open
test_snapshots_publish_open_calls_with_a_bound
