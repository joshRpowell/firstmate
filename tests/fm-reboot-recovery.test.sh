#!/usr/bin/env bash
# Behavioral coverage for bin/fm-reboot-recovery.sh, the post-reboot sweep the
# watcher runs once per process: an unchanged or first-seen boot identity is a
# no-op, a changed one relaunches only this home's dead, non-terminal direct
# reports through the control plane and queues one summary wake, and a rerun in
# the same boot does nothing.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SWEEP="$ROOT/bin/fm-reboot-recovery.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-reboot-recovery)

# A world is one home plus a fake tool directory:
#   fakebin/tmux            inventory lists every window except those named
#                           *-gone; a window named *-live runs claude, every
#                           other one a bare shell
#   fakebin/fm-crew-state.sh prints crew/<id> when present, else unknown
#   fakebin/fm-control.sh   appends "<id> <verb>" to control.log and exits with
#                           control/<id>.rc (default 0) after printing its body
make_world() { # <name>
  WORLD="$TMP_ROOT/$1"
  HOME_DIR="$WORLD/home"
  FAKE="$WORLD/fakebin"
  mkdir -p "$HOME_DIR"/{state,data,config} "$FAKE" "$WORLD/crew" "$WORLD/control"
  : > "$WORLD/control.log"
  printf 'boot-one\n' > "$WORLD/boot_id"
  cat > "$FAKE/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows)
    for m in "${FM_FAKE_STATE:?}"/*.meta; do
      w=$(sed -n 's/^window=[^:]*://p' "$m")
      case "$w" in *-gone) ;; *) printf '%s\n' "$w" ;; esac
    done
    ;;
  display-message)
    case "$*" in
      *pane_current_command*)
        case "$*" in *-live*) printf 'claude\n' ;; *) printf 'zsh\n' ;; esac ;;
      *) printf '%%1\n' ;;
    esac
    ;;
esac
exit 0
SH
  cat > "$FAKE/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
f="${FM_FAKE_WORLD:?}/crew/$1"
if [ -f "$f" ]; then cat "$f"; else printf 'state: unknown · source: none · fake\n'; fi
SH
  cat > "$FAKE/fm-control.sh" <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "$1" "$2" >> "${FM_FAKE_WORLD:?}/control.log"
rc_file="$FM_FAKE_WORLD/control/$1.rc"
if [ -f "$rc_file" ]; then
  printf 'refused: endpoint cannot be reclaimed\n'
  exit "$(cat "$rc_file")"
fi
printf 'relaunched %s\n' "$1"
SH
  chmod +x "$FAKE"/*
}

# write_task <id> <window-suffix> [kind] [crew-state-line]
write_task() {
  local id=$1 suffix=$2 kind=${3:-ship} crew=${4:-}
  {
    printf 'window=fmtest:%s-%s\n' "$id" "$suffix"
    printf 'kind=%s\n' "$kind"
    printf 'backend=tmux\n'
    printf 'harness=claude\n'
  } > "$HOME_DIR/state/$id.meta"
  [ -z "$crew" ] || printf '%s\n' "$crew" > "$WORLD/crew/$id"
}

run_sweep() {
  PATH="$FAKE:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_BOOT_ID_FILE="$WORLD/boot_id" FM_FAKE_STATE="$HOME_DIR/state" FM_FAKE_WORLD="$WORLD" \
    FM_REBOOT_RECOVERY_CREW_STATE_BIN="$FAKE/fm-crew-state.sh" \
    FM_REBOOT_RECOVERY_CONTROL_BIN="$FAKE/fm-control.sh" \
    "$SWEEP" sweep
}

wake_rows() { # <key-prefix>
  awk -F '\t' -v p="$1" 'index($4, p) == 1' "$HOME_DIR/state/.wake-queue" 2>/dev/null | wc -l | tr -d ' '
}

test_first_seen_boot_is_a_baseline() {
  local out
  make_world baseline
  write_task t1 dead
  out=$(run_sweep) || fail "baseline sweep failed"
  [ -z "$out" ] || fail "baseline sweep printed: $out"
  [ "$(cat "$HOME_DIR/state/.reboot-recovery-boot")" = boot-one ] || fail "baseline did not record the boot"
  [ ! -s "$WORLD/control.log" ] || fail "baseline relaunched: $(cat "$WORLD/control.log")"
  [ "$(wake_rows reboot-recovery:)" = 0 ] || fail "baseline queued a wake"
  pass "a first-seen boot identity is recorded without relaunching anything"
}

test_unchanged_boot_is_a_noop() {
  local out
  make_world unchanged
  write_task t1 dead
  printf 'boot-one\n' > "$HOME_DIR/state/.reboot-recovery-boot"
  out=$(run_sweep) || fail "unchanged sweep failed"
  [ -z "$out" ] || fail "unchanged sweep printed: $out"
  [ ! -s "$WORLD/control.log" ] || fail "unchanged boot relaunched: $(cat "$WORLD/control.log")"
  [ ! -e "$HOME_DIR/state/.wake-queue" ] || [ "$(wake_rows reboot-recovery:)" = 0 ] || fail "unchanged boot queued a wake"
  pass "an unchanged boot identity is a silent no-op"
}

test_changed_boot_relaunches_only_dead_nonterminal_reports() {
  local out expected
  make_world changed
  printf 'boot-zero\n' > "$HOME_DIR/state/.reboot-recovery-boot"
  write_task a-unknown dead
  write_task b-runfail dead ship 'state: failed · source: run-step · run failed during restart'
  write_task c-done dead ship 'state: done · source: status-log · finished'
  write_task d-paused dead ship 'state: paused · source: status-log · waiting on CI'
  write_task e-parked dead ship 'state: parked · source: run-step · awaiting approval'
  write_task f-blocked dead ship 'state: blocked · source: status-log · needs a credential'
  write_task g-declfail dead ship 'state: failed · source: status-log · gave up'
  write_task h-active dead ship 'state: working · source: run-step · running'
  write_task i-scout gone scout 'state: working · source: status-log · digging'
  write_task j-live live
  write_task k-refused dead
  printf '1\n' > "$WORLD/control/k-refused.rc"
  write_task sm-x dead secondmate
  out=$(run_sweep) || fail "changed-boot sweep failed: $out"

  expected=$(printf '%s\n' 'a-unknown relaunch' 'b-runfail relaunch' 'i-scout relaunch' 'k-refused relaunch')
  [ "$(cat "$WORLD/control.log")" = "$expected" ] \
    || fail "wrong relaunch set: $(cat "$WORLD/control.log")"
  case "$out" in
    'check: reboot recovery: recovered 11, resumed 3 (a-unknown, b-runfail, i-scout), skipped 8 ('*) ;;
    *) fail "unexpected summary: $out" ;;
  esac
  for expected in 'c-done: terminal outcome (done)' 'd-paused: paused by declaration' \
    'e-parked: parked at a validation gate' 'f-blocked: blocked, awaiting firstmate' \
    'g-declfail: terminal outcome (failed)' 'h-active: validation run still active' \
    'j-live: endpoint live' 'k-refused: relaunch failed: refused: endpoint cannot be reclaimed'; do
    case "$out" in *"$expected"*) ;; *) fail "summary lacks '$expected': $out" ;; esac
  done
  case "$out" in *sm-x*) fail "a secondmate was swept: $out" ;; esac
  [ "$(wake_rows reboot-recovery:boot-one)" = 1 ] || fail "expected one durable summary wake row"
  awk -F '\t' '$4 == "reboot-recovery:boot-one"' "$HOME_DIR/state/.wake-queue" | grep -Fq "$out" \
    || fail "the queued row does not carry the printed summary"
  [ "$(cat "$HOME_DIR/state/.reboot-recovery-boot")" = boot-one ] || fail "the sweep did not record the new boot"

  out=$(run_sweep) || fail "rerun failed"
  [ -z "$out" ] || fail "rerun printed: $out"
  [ "$(wc -l < "$WORLD/control.log" | tr -d ' ')" = 4 ] || fail "rerun relaunched again: $(cat "$WORLD/control.log")"
  [ "$(wake_rows reboot-recovery:)" = 1 ] || fail "rerun queued another wake"
  pass "a changed boot relaunches only dead non-terminal direct reports, once"
}

test_sweep_touches_only_its_own_home() {
  local other out
  make_world own-home
  printf 'boot-zero\n' > "$HOME_DIR/state/.reboot-recovery-boot"
  other="$WORLD/other-home"
  mkdir -p "$other/state"
  printf 'window=fmtest:z-dead\nkind=ship\nbackend=tmux\n' > "$other/state/z.meta"
  printf 'boot-zero\n' > "$other/state/.reboot-recovery-boot"
  out=$(run_sweep) || fail "sweep failed"
  [ -z "$out" ] || fail "a home with no direct reports printed: $out"
  [ ! -s "$WORLD/control.log" ] || fail "another home's report was relaunched: $(cat "$WORLD/control.log")"
  [ "$(cat "$other/state/.reboot-recovery-boot")" = boot-zero ] || fail "another home's boot record changed"
  [ "$(cat "$HOME_DIR/state/.reboot-recovery-boot")" = boot-one ] || fail "an empty home did not record the boot"
  pass "the sweep reads only its own home and an empty home records the boot silently"
}

test_watcher_runs_the_sweep_and_wakes_with_its_summary() {
  local out pid i
  make_world watcher
  printf 'boot-zero\n' > "$HOME_DIR/state/.reboot-recovery-boot"
  write_task w-dead dead
  out="$WORLD/watch.out"
  PATH="$FAKE:$PATH" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_BOOT_ID_FILE="$WORLD/boot_id" FM_FAKE_STATE="$HOME_DIR/state" FM_FAKE_WORLD="$WORLD" \
    FM_REBOOT_RECOVERY_CREW_STATE_BIN="$FAKE/fm-crew-state.sh" \
    FM_REBOOT_RECOVERY_CONTROL_BIN="$FAKE/fm-control.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" 2>&1 &
  pid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "the watcher did not wake on the reboot sweep: $(cat "$out")"
  fi
  wait "$pid" 2>/dev/null || true
  grep -Fxq 'check: reboot recovery: recovered 1, resumed 1 (w-dead), skipped 0' "$out" \
    || fail "the watcher did not print the sweep summary: $(cat "$out")"
  [ "$(cat "$WORLD/control.log")" = 'w-dead relaunch' ] || fail "the watcher sweep did not relaunch: $(cat "$WORLD/control.log")"
  pass "the watcher's first cycle after a reboot runs the sweep and wakes with its summary"
}

fm_test_run \
  test_first_seen_boot_is_a_baseline \
  test_unchanged_boot_is_a_noop \
  test_changed_boot_relaunches_only_dead_nonterminal_reports \
  test_sweep_touches_only_its_own_home \
  test_watcher_runs_the_sweep_and_wakes_with_its_summary
