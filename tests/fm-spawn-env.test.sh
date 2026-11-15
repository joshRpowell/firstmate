#!/usr/bin/env bash
# tests/fm-spawn-env.test.sh - ship and scout launches carry config/spawn-env's
# per-project variables and the task scratch directory as FM_SCRATCH.
#
# The assertions never read bin/fm-spawn.sh's source. They drive the real spawn
# against a fake pane and a real isolated git worktree, then EXECUTE the launch
# command the pane received, with the harness binary replaced by a probe that
# prints the environment it was started with.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-env)

# make_case <name> <harness> <id>...
# Echoes "<case-dir>|<home>|<project>|<worktree>|<fakebin>|<launch-log>|<pane-log>".
make_case() {
  local name=$1 harness=$2 case_dir home proj wt fakebin launchlog panelog id
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  panelog="$case_dir/pane.log"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  for id in "$@"; do
    fm_test_spawn_brief "$home" "$id"
  done
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog|$panelog"
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG PANE_LOG <<EOF
$1
EOF
}

run_case_spawn() {
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

# The probe prints one NAME=value line per variable under test.
install_env_probe() {  # <fakebin> <harness>
  cat > "$1/$2" <<'SH'
#!/bin/sh
printf 'PROJECT_ROOT=%s\n' "${PROJECT_ROOT-unset}"
printf 'ODD=%s\n' "${ODD-unset}"
printf 'FM_SCRATCH=%s\n' "${FM_SCRATCH-unset}"
SH
  chmod +x "$1/$2"
}

emitted_launch_env() {  # <fakebin> <launch-log> <pane-log>
  local fakebin=$1 launchlog=$2 panelog=$3 launch preamble
  launch=$(cat "$launchlog")
  preamble=$(grep '^export ' "$panelog")
  env -i HOME="$TMP_ROOT/pane-home" PATH="$fakebin:$PATH" TERM=xterm \
    TMUX=synthetic-pane PROJECT_ROOT=ambient \
    /bin/sh -c "$preamble
$launch"
}

probe_value() {  # <probe-output> <name>
  printf '%s\n' "$1" | sed -n "s/^$2=//p"
}

write_spawn_env() {  # <home> <project-name>
  cat > "$1/config/spawn-env" <<EOF
# per-project worker environment
$2 PROJECT_ROOT={worktree}

$2 ODD=a \$HOME 'q' {worktree}/x
other-project PROJECT_ROOT=/elsewhere
EOF
}

test_ship_and_scout_receive_project_env_and_scratch() {
  local kind setting id rec out status seen want_scratch
  for kind in ship scout; do
    for setting in absent enabled; do
      id="env-$kind-$setting-a1"
      rec=$(make_case "env-$kind-$setting" codex "$id")
      read_case "$rec"
      write_spawn_env "$HOME_DIR" "$(basename "$PROJ_DIR")"
      [ "$setting" = absent ] || : > "$HOME_DIR/config/launch-env-allowlist"
      if [ "$kind" = ship ]; then
        out=$(run_case_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
      else
        out=$(run_case_spawn "$id" "$PROJ_DIR" --scout)
      fi
      status=$?
      expect_code 0 "$status" "$kind spawn with allowlist=$setting should succeed: $out"
      install_env_probe "$FAKEBIN_DIR" codex
      seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
        || fail "$kind, allowlist $setting: the emitted launch failed to run"
      assert_equals "$WT_DIR" "$(probe_value "$seen" PROJECT_ROOT)" \
        "$kind, allowlist $setting: {worktree} must expand to the task's own worktree, overriding the ambient value"
      assert_equals "a \$HOME 'q' $WT_DIR/x" "$(probe_value "$seen" ODD)" \
        "$kind, allowlist $setting: a value must arrive literally apart from {worktree}"
      want_scratch="$FM_SCRATCH_ROOT/$id"
      assert_equals "$want_scratch" "$(probe_value "$seen" FM_SCRATCH)" \
        "$kind, allowlist $setting: FM_SCRATCH must name the task scratch directory"
      [ -d "$want_scratch" ] || fail "$kind, allowlist $setting: the scratch directory was not created"
    done
  done
  pass "ship and scout launches carry the project's spawn-env values and FM_SCRATCH in both allowlist postures"
}

test_other_projects_and_secondmates_are_unaffected() {
  local rec out status seen sm
  rec=$(make_case env-other codex env-other-a1)
  read_case "$rec"
  write_spawn_env "$HOME_DIR" not-this-project
  out=$(run_case_spawn env-other-a1 "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a spawn for an unlisted project should succeed: $out"
  install_env_probe "$FAKEBIN_DIR" codex
  seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
    || fail "unlisted project: the emitted launch failed to run"
  assert_equals ambient "$(probe_value "$seen" PROJECT_ROOT)" \
    "a project with no spawn-env lines must keep the ambient value"
  assert_equals unset "$(probe_value "$seen" ODD)" \
    "another project's spawn-env lines must not apply"

  rec=$(make_case env-secondmate codex env-sm)
  read_case "$rec"
  sm="$CASE_DIR/secondmate-home"
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' env-sm > "$sm/.fm-secondmate-home"
  printf 'charter for env-sm\n' > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
  write_spawn_env "$HOME_DIR" "$(basename "$sm")"
  out=$(run_case_spawn env-sm "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "secondmate spawn should succeed: $out"
  install_env_probe "$FAKEBIN_DIR" codex
  seen=$(emitted_launch_env "$FAKEBIN_DIR" "$LAUNCH_LOG" "$PANE_LOG") \
    || fail "secondmate: the emitted launch failed to run"
  assert_equals unset "$(probe_value "$seen" ODD)" "a secondmate launch must not receive spawn-env values"
  assert_equals unset "$(probe_value "$seen" FM_SCRATCH)" "a secondmate launch must not receive FM_SCRATCH"
  [ ! -e "$FM_SCRATCH_ROOT/env-sm" ] || fail "a secondmate spawn created a scratch directory"
  pass "unlisted projects keep their environment and secondmates get neither spawn-env values nor scratch"
}

test_malformed_config_refuses_before_launch() {
  local line n=0 rec out status
  for line in 'no-assignment-here' 'proj 1BAD=x' 'proj FM_TASK_ID=x' 'proj GIT_CONFIG_COUNT=1' \
    'proj ROOT={workdir}'; do
    n=$((n + 1))
    rec=$(make_case "env-bad-$n" codex "env-bad-$n")
    read_case "$rec"
    printf '%s\n' "${line/proj/$(basename "$PROJ_DIR")}" > "$HOME_DIR/config/spawn-env"
    out=$(run_case_spawn "env-bad-$n" "$PROJ_DIR" --mode no-mistakes --yolo off)
    status=$?
    [ "$status" -ne 0 ] || fail "config/spawn-env line '$line' should refuse the spawn: $out"
    assert_contains "$out" "config/spawn-env line 1" "the refusal for '$line' should name the config line"
    [ ! -s "$LAUNCH_LOG" ] || fail "a refused spawn for '$line' still sent a launch command"
    [ ! -e "$HOME_DIR/state/env-bad-$n.meta" ] || fail "a refused spawn for '$line' still wrote a task record"
  done
  pass "malformed lines, reserved names, and unknown tokens refuse before any launch or record"
}

# --- relaunch ---------------------------------------------------------------
# Minimal pane lifecycle for bin/fm-control.sh relaunch, as in
# tests/fm-spawn-compact-adviser-disable.test.sh.
make_relaunch_stub() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      case "$payload" in
        ". '"*"'")
          staged=${payload#". '"}
          staged=${staged%"'"}
          [ ! -f "$staged" ] || payload=$(cat "$staged")
          ;;
      esac
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit) printf 'zsh' > "$D/command" ;;
        *'encode launch-brief'*) printf '%s\n' "$payload" > "$D/launch"; printf 'codex' > "$D/command" ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
}

test_relaunch_carries_project_env_and_scratch() {
  local dir home proj wt id out status seen launch preamble
  id=env-relaunch-a1
  dir="$TMP_ROOT/relaunch"
  home="$dir/home"
  proj="$dir/proj"
  wt="$dir/wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dir/fake" "$dir/user-home"
  touch "$home/state/.last-watcher-beat"
  write_spawn_env "$home" proj
  make_relaunch_stub "$dir"
  fm_git_worktree "$proj" "$wt" "wt-env-relaunch"
  fm_test_spawn_brief "$home" "$id"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'codex' > "$dir/fake/command"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  {
    echo "window=fmses:fm-$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=codex"
    echo "kind=ship"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "tasktmp=$dir/tasktmp"
    echo "model=default"
    echo "effort=default"
  } > "$home/state/$id.meta"

  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_FAKE_DIR="$dir/fake" \
    HOME="$dir/user-home" CLAUDE_CONFIG_DIR='' FM_SPAWN_NO_GUARD=1 \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    "$CONTROL" "$id" relaunch --note 'replacement continues the same task' 2>&1)
  status=$?
  expect_code 0 "$status" "relaunch should succeed: $out"
  launch=$(cat "$dir/fake/launch")
  [ -n "$launch" ] || fail "relaunch sent no replacement launch command"
  install_env_probe "$dir/fakebin" codex
  preamble=$(grep '^export ' "$dir/fake/keys")
  seen=$(env -i HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" TERM=xterm \
    TMUX=synthetic-pane PROJECT_ROOT=ambient \
    /bin/sh -c "$preamble
$launch") \
    || fail "relaunch: the replacement launch failed to run"
  assert_equals "$wt" "$(probe_value "$seen" PROJECT_ROOT)" \
    "a relaunched worker must receive the project's spawn-env value for its recorded worktree"
  assert_equals "$FM_SCRATCH_ROOT/$id" "$(probe_value "$seen" FM_SCRATCH)" \
    "a relaunched worker must receive its task scratch directory"
  pass "relaunch rebuilds the project's spawn-env values and FM_SCRATCH for the replacement worker"
}

test_ship_and_scout_receive_project_env_and_scratch
test_other_projects_and_secondmates_are_unaffected
test_malformed_config_refuses_before_launch
test_relaunch_carries_project_env_and_scratch
