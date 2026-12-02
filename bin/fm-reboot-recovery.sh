#!/usr/bin/env bash
# fm-reboot-recovery.sh - the post-reboot recovery sweep for one firstmate home.
#
# Usage: fm-reboot-recovery.sh sweep [--beat <file>]
#
# WHY THIS EXISTS. A host reboot ends every worker session in a home at once,
# and nothing in ordinary supervision resumes them: the stale-pane path needs a
# live pane to observe, the inactive-outcome scan only reports terminal
# outcomes, and the dead-endpoint playbook (stuck-crewmate-recovery) waits for a
# supervisor turn to read the session-start digest. So after a reboot a home's
# work sat stopped until someone happened to look.
#
# WHO RUNS IT. bin/fm-watch.sh runs `sweep` once per watcher process, so the
# first supervision cycle a home starts after a reboot is the one that sweeps.
# The watcher running is itself the re-established monitoring: its own cycle
# re-arms registered checks, PR polls, process-event sources, and the
# secondmate liveness tick. Every later watcher start in the same boot is the
# fast no-op below.
#
# THE BOOT GATE. The host boot identity (Linux kernel boot_id; macOS
# kern.boottime) is compared with state/.reboot-recovery-boot, the identity this
# home last swept or baselined under. Equal is a silent no-op. An absent record
# is a baseline, not a reboot: the identity is recorded and nothing is
# relaunched, so a home's first watcher after this script lands never acts on
# endpoints that died for unrelated reasons. An unreadable identity also does
# nothing. FM_BOOT_ID_FILE names a file to read the identity from instead.
#
# THE SWEEP. Only this home's own recorded direct reports are considered:
# state/<id>.meta records with kind ship or scout (secondmates belong to the
# watcher's secondmate liveness tick). Each one is relaunched through the
# control plane's ordinary `bin/fm-control.sh <id> relaunch --note ...` - the
# same worktree, branch, brief, and recorded harness - only when BOTH hold:
#   - its recorded endpoint reads `dead` or `missing` from the recovery-grade
#     fm_backend_agent_state classifier (bin/fm-backend.sh); `alive`,
#     `ambiguous`, `unreadable`, `unverified`, and an absent endpoint are
#     skipped, and
#   - bin/fm-crew-state.sh reports no terminal outcome and no declared wait:
#     `done` and a status-log `failed` are terminal; `paused` and `parked` are
#     left alone; `blocked` waits on firstmate's answer; `working` from an
#     attributed no-mistakes run step is an active run the stuck-crewmate
#     playbook keeps supervising. A run-step `failed` (a run that died with the
#     restart), a status-log `working`, and `unknown` are relaunched; whether a
#     failed run is re-driven is the relaunched worker's own brief, never this
#     sweep's.
# A relaunch that fm-control refuses or that fails is reported as skipped with
# its first output line; fm-control itself never tears down or discards work.
# Nothing here reads or touches another home's endpoints or records.
#
# THE SUMMARY. A sweep that reconciled at least one direct report appends one
# durable `check` wake row, keyed reboot-recovery:<boot-id>, and prints it:
#   check: reboot recovery: recovered N, resumed M (<ids>), skipped K (<id>: <reason>; ...)
# N counts the direct reports reconciled, M those relaunched, K the rest. The
# boot record is written only after that row is queued, so an interrupted sweep
# reruns on the next watcher start; relaunched reports then read alive and are
# skipped, which is the idempotence. A home with no direct reports records the
# boot silently.
#
# Concurrency: state/.reboot-recovery.lock makes the sweep single-flight; a busy
# lock is a silent no-op. Every endpoint read, current-state read, and relaunch
# is bounded (FM_REBOOT_RECOVERY_READ_TIMEOUT, default 30s, and
# FM_REBOOT_RECOVERY_RELAUNCH_TIMEOUT, default 240s), and --beat names a file
# touched before each direct report, which the watcher points at its own
# liveness beacon so a long sweep is not mistaken for a stalled watcher.
# FM_REBOOT_RECOVERY_CREW_STATE_BIN and FM_REBOOT_RECOVERY_CONTROL_BIN replace
# the two delegated owners for tests.
#
# Exit status: 0 for a no-op or a completed sweep; nonzero when the summary row
# or the boot record could not be written.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
BOOT_RECORD="$STATE/.reboot-recovery-boot"
SWEEP_LOCK="$STATE/.reboot-recovery.lock"
CREW_STATE_BIN="${FM_REBOOT_RECOVERY_CREW_STATE_BIN:-$SCRIPT_DIR/fm-crew-state.sh}"
CONTROL_BIN="${FM_REBOOT_RECOVERY_CONTROL_BIN:-$SCRIPT_DIR/fm-control.sh}"
READ_TIMEOUT=${FM_REBOOT_RECOVERY_READ_TIMEOUT:-30}
case "$READ_TIMEOUT" in ''|*[!0-9]*|0) READ_TIMEOUT=30 ;; esac
RELAUNCH_TIMEOUT=${FM_REBOOT_RECOVERY_RELAUNCH_TIMEOUT:-240}
case "$RELAUNCH_TIMEOUT" in ''|*[!0-9]*|0) RELAUNCH_TIMEOUT=240 ;; esac

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

current_boot_id() {
  local id='' file=${FM_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}
  if [ -n "${FM_BOOT_ID_FILE:-}" ] || [ -r "$file" ]; then
    IFS= read -r id < "$file" 2>/dev/null || true
  elif [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    id=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/^[^0-9]*sec = \([0-9][0-9]*\).*/\1/p')
  fi
  case "$id" in ''|*[!A-Za-z0-9-]*) return 1 ;; esac
  printf '%s' "$id"
}

recorded_boot_id() {
  local id=''
  [ -f "$BOOT_RECORD" ] || return 1
  IFS= read -r id < "$BOOT_RECORD" 2>/dev/null || true
  printf '%s' "$id"
}

write_boot_record() {  # <boot-id>
  local tmp="$BOOT_RECORD.tmp.$$"
  if printf '%s\n' "$1" > "$tmp" 2>/dev/null && mv -f "$tmp" "$BOOT_RECORD" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

one_line() {  # <text> -> first line, whitespace collapsed, at most 120 chars
  printf '%s\n' "$1" | sed -n '1{s/[[:space:]]\{1,\}/ /g;s/^ //;s/ $//;p;}' | cut -c1-120
}

# The recovery-grade endpoint verdict, read in its own bash so a read that hangs
# or dies costs only this report's verdict.
endpoint_state() {  # <backend> <target>
  local out
  # shellcheck disable=SC2016  # Positional parameters expand inside the child bash.
  out=$(fm_run_timed "$READ_TIMEOUT" bash -c '. "$1"; fm_backend_agent_state "$2" "$3"' \
    _ "$SCRIPT_DIR/fm-backend.sh" "$1" "$2" 2>/dev/null) || out=''
  printf '%s' "${out:-unreadable}"
}

relaunch_note() {
  printf '%s' "Your previous session ended when this host rebooted; the post-reboot recovery sweep relaunched you in the same worktree. Your commits and uncommitted changes are as you left them. Re-read your status log and steering inbox, check the state of any validation run you started, and continue the task from where it stopped under your brief."
}

RESUMED='' SKIPPED='' N=0 M=0 K=0

skip() {  # <id> <reason>
  K=$((K + 1))
  SKIPPED="${SKIPPED:+$SKIPPED; }$1: $2"
}

reconcile_one() {  # <meta> <id>
  local meta=$1 id=$2 backend target endpoint line cstate csource out rc
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  if [ -z "$target" ]; then
    skip "$id" "no recorded endpoint"
    return 0
  fi
  endpoint=$(endpoint_state "$backend" "$target")
  case "$endpoint" in
    dead|missing) ;;
    alive) skip "$id" "endpoint live"; return 0 ;;
    *) skip "$id" "endpoint $endpoint"; return 0 ;;
  esac
  line=$(fm_run_timed "$READ_TIMEOUT" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_CREW_STATE_NO_FORGE=1 "$CREW_STATE_BIN" "$id" 2>/dev/null) || line=''
  cstate=$(printf '%s\n' "$line" | sed -n '1s/^state: \([a-z-]*\).*/\1/p')
  csource=$(printf '%s\n' "$line" | sed -n '1s/^state: [a-z-]* · source: \([a-z-]*\).*/\1/p')
  case "$cstate:$csource" in
    :*) skip "$id" "current state unreadable"; return 0 ;;
    done:*) skip "$id" "terminal outcome (done)"; return 0 ;;
    failed:run-step) ;;
    failed:*) skip "$id" "terminal outcome (failed)"; return 0 ;;
    paused:*) skip "$id" "paused by declaration"; return 0 ;;
    parked:*) skip "$id" "parked at a validation gate"; return 0 ;;
    blocked:*) skip "$id" "blocked, awaiting firstmate"; return 0 ;;
    working:run-step) skip "$id" "validation run still active"; return 0 ;;
  esac
  rc=0
  out=$(fm_run_timed "$RELAUNCH_TIMEOUT" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$CONTROL_BIN" "$id" relaunch --note "$(relaunch_note)" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    M=$((M + 1))
    RESUMED="${RESUMED:+$RESUMED, }$id"
  elif [ "$rc" -eq 124 ]; then
    skip "$id" "relaunch did not finish within ${RELAUNCH_TIMEOUT}s"
  else
    skip "$id" "relaunch failed: $(one_line "$out")"
  fi
}

cmd_sweep() {
  local beat='' boot recorded meta id kind summary key
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --beat) [ "$#" -ge 2 ] || { usage >&2; return 2; }; beat=$2; shift 2 ;;
      *) usage >&2; return 2 ;;
    esac
  done
  [ -d "$STATE" ] || return 0
  boot=$(current_boot_id) || return 0
  if ! recorded=$(recorded_boot_id); then
    write_boot_record "$boot" || { echo "fm-reboot-recovery: cannot write $BOOT_RECORD" >&2; return 1; }
    return 0
  fi
  [ "$recorded" != "$boot" ] || return 0

  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  fm_lock_try_acquire "$SWEEP_LOCK" || return 0
  trap 'fm_lock_release "$SWEEP_LOCK" 2>/dev/null || true' EXIT
  recorded=$(recorded_boot_id) || recorded=''
  [ "$recorded" != "$boot" ] || return 0

  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    kind=$(fm_meta_get "$meta" kind)
    case "${kind:-ship}" in ship|scout) ;; *) continue ;; esac
    [ -z "$(fm_meta_get "$meta" remote_host)" ] || continue
    [ -z "$beat" ] || touch "$beat" 2>/dev/null || true
    N=$((N + 1))
    reconcile_one "$meta" "$id"
  done

  if [ "$N" -gt 0 ]; then
    summary="check: reboot recovery: recovered $N, resumed $M${RESUMED:+ ($RESUMED)}, skipped $K${SKIPPED:+ ($SKIPPED)}"
    key="reboot-recovery:$boot"
    if ! fm_wake_queued_keys check | grep -Fx "$key" >/dev/null 2>&1; then
      fm_wake_append check "$key" "$summary" || {
        echo "fm-reboot-recovery: could not queue the summary wake: $summary" >&2
        return 1
      }
    fi
  fi
  write_boot_record "$boot" || { echo "fm-reboot-recovery: cannot write $BOOT_RECORD" >&2; return 1; }
  [ "$N" -eq 0 ] || printf '%s\n' "$summary"
}

case "${1:-}" in
  -h|--help) usage ;;
  sweep) shift; cmd_sweep "$@" ;;
  *) usage >&2; exit 2 ;;
esac
