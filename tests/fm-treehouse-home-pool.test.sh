#!/usr/bin/env bash
# Regression tests for per-home Treehouse pools (fm_treehouse_spawn_root).
#
# Treehouse names a pool by clone basename plus a hash of the origin URL, so a
# secondmate home's clone of a project the main home also clones would draw
# worktrees of the MAIN home's clone from the shared default pool.
# These tests prove the main home keeps the default pool unchanged, a secondmate
# home allocates from its own root, a worktree of another clone is refused at
# spawn, the secondmate root sits outside every firstmate home, and - against the real treehouse binary when installed - that each
# home's slot belongs to its own clone and teardown returns it to that pool.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-treehouse-home-pool)

# make_homes <name>: a bare origin, a main home and a local secondmate home
# below it, each holding its own clone of that origin at projects/proj.
make_homes() {
  local case_dir=$TMP_ROOT/$1 home
  mkdir -p "$case_dir"
  git init -q --bare -b main "$case_dir/origin.git"
  git clone -q "$case_dir/origin.git" "$case_dir/seed" 2>/dev/null
  git -C "$case_dir/seed" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  git -C "$case_dir/seed" push -q origin HEAD:main
  for home in main mate; do
    mkdir -p "$case_dir/$home/data" "$case_dir/$home/state" "$case_dir/$home/config" "$case_dir/$home/projects"
    printf 'codex\n' > "$case_dir/$home/config/crew-harness"
    touch "$case_dir/$home/state/.last-watcher-beat"
    git clone -q "$case_dir/origin.git" "$case_dir/$home/projects/proj"
  done
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$case_dir/main" \
    > "$case_dir/mate/.fm-secondmate-parent"
  CASE_DIR=$(CDPATH='' cd -- "$case_dir" && pwd -P)
}

# home_root <home> [user-home]: fixture spawns inherit the private Treehouse
# root from tests/lib.sh. A supplied user home exercises Treehouse's default.
home_root() {
  local home=$1 user_home=${2:-$1/user-home} pool_root=${TREEHOUSE_ROOT:-}
  [ "$#" -lt 2 ] || pool_root=
  mkdir -p "$user_home"
  HOME="$user_home" TREEHOUSE_ROOT="$pool_root" FM_HOME="$home" bash -c '. "$1"; fm_treehouse_spawn_root "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$1"
}

spawn_in() {  # <home> <pane> <id>
  local home=$1 pane=$2 id=$3 fakebin
  fakebin=$(make_spawn_fakebin "$CASE_DIR/fake-$id")
  fm_test_spawn_brief "$home" "$id"
  FM_FAKE_PANE_LOG="$CASE_DIR/pane-$id.log" \
    fm_test_run_spawn "$home" "$pane" "$fakebin" "$id" "$home/projects/proj" --scout
}

test_main_home_keeps_the_default_pool() {
  local out status root
  make_homes main-default
  root=$(home_root "$CASE_DIR/main") || fail "the main home's Treehouse root did not resolve"
  assert_equals "" "$root" "the main home must keep Treehouse's own default root"
  git -C "$CASE_DIR/main/projects/proj" worktree add -q --detach "$CASE_DIR/main-slot" HEAD
  out=$(spawn_in "$CASE_DIR/main" "$CASE_DIR/main-slot" main-default-r1)
  status=$?
  expect_code 0 "$status" "the main home spawn should launch"$'\n'"$out"
  grep -Fx -- 'treehouse get' "$CASE_DIR/pane-main-default-r1.log" >/dev/null ||
    fail "the main home spawn did not run a plain treehouse get"
  assert_no_grep '--root' "$CASE_DIR/pane-main-default-r1.log" \
    "the main home spawn must not override the Treehouse root"
  pass "the main home allocates from Treehouse's default pool exactly as before"
}

test_secondmate_home_gets_its_own_pool() {
  local out status root
  make_homes mate-own
  root=$(home_root "$CASE_DIR/mate") || fail "the secondmate home's Treehouse root did not resolve"
  case "$root" in
    "$TREEHOUSE_ROOT/fm-secondmate/"?*) ;;
    *) fail "a secondmate home must allocate from its own root under the private Treehouse root: $root" ;;
  esac
  git -C "$CASE_DIR/mate/projects/proj" worktree add -q --detach "$CASE_DIR/mate-slot" HEAD
  out=$(spawn_in "$CASE_DIR/mate" "$CASE_DIR/mate-slot" mate-own-r1)
  status=$?
  expect_code 0 "$status" "the secondmate home spawn should launch"$'\n'"$out"
  grep -Fx -- "treehouse --root '$root' get" "$CASE_DIR/pane-mate-own-r1.log" >/dev/null ||
    fail "the secondmate home spawn did not allocate from its own Treehouse root"
  assert_grep "worktree=$CASE_DIR/mate-slot" "$CASE_DIR/mate/state/mate-own-r1.meta" \
    "the secondmate home spawn did not publish its own clone's worktree"
  pass "a secondmate home with a same-origin clone allocates from its own pool"
}

test_worktree_of_another_clone_is_refused() {
  local out status
  make_homes mate-cross
  git -C "$CASE_DIR/main/projects/proj" worktree add -q --detach "$CASE_DIR/main-slot" HEAD
  out=$(spawn_in "$CASE_DIR/mate" "$CASE_DIR/main-slot" mate-cross-r1)
  status=$?
  [ "$status" -ne 0 ] || fail "a secondmate spawn launched in a worktree of the main home's clone"$'\n'"$out"
  assert_contains "$out" "is not a worktree of the spawning project" \
    "the cross-clone refusal did not explain itself"
  [ ! -e "$CASE_DIR/mate/state/mate-cross-r1.meta" ] \
    || fail "a refused cross-clone spawn published task metadata"
  pass "a worktree of another clone of the same origin is refused at spawn"
}

test_secondmate_root_sits_outside_every_firstmate_home() {
  local user_home root dir other_root
  make_homes outside
  user_home="$CASE_DIR/user-home"
  # Each home is a firstmate checkout whose CLAUDE.md imports the supervisor AGENTS.md.
  for dir in "$CASE_DIR/main" "$CASE_DIR/mate"; do
    printf '@AGENTS.md\n' > "$dir/CLAUDE.md"
    printf '# supervisor\n' > "$dir/AGENTS.md"
    mkdir -p "$dir/.claude"
  done
  root=$(home_root "$CASE_DIR/mate" "$user_home") || fail "the secondmate home's Treehouse root did not resolve"
  case "$root" in
    "$user_home/.treehouse/fm-secondmate/"?*) ;;
    *) fail "the secondmate Treehouse root is not under the user's ~/.treehouse/fm-secondmate: $root" ;;
  esac
  case "$root/" in
    "$CASE_DIR/main/"*|"$CASE_DIR/mate/"*) fail "the secondmate Treehouse root sits inside a firstmate home: $root" ;;
  esac
  # Every ancestor below the user's home must be free of agent instructions.
  dir=$root
  while [ "$dir" != "$user_home" ]; do
    for f in CLAUDE.md AGENTS.md .claude; do
      [ ! -e "$dir/$f" ] || fail "the secondmate Treehouse root has an instruction-bearing ancestor: $dir/$f"
    done
    [ -e "$dir/.fm-secondmate-parent" ] && fail "the secondmate Treehouse root has a firstmate-home ancestor: $dir"
    dir=$(dirname "$dir")
  done
  assert_equals "$root" "$(home_root "$CASE_DIR/mate" "$user_home")" \
    "the secondmate Treehouse root must be stable across calls"
  mkdir -p "$CASE_DIR/mate2/projects"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$CASE_DIR/main" \
    > "$CASE_DIR/mate2/.fm-secondmate-parent"
  other_root=$(home_root "$CASE_DIR/mate2" "$user_home") || fail "a second secondmate home's root did not resolve"
  [ "$other_root" != "$root" ] || fail "two secondmate homes share one Treehouse root: $root"
  pass "a secondmate Treehouse root is stable, per-home, and outside every firstmate home"
}

common_dir() {  # <path>
  (CDPATH='' cd -- "$(git -C "$1" rev-parse --path-format=absolute --git-common-dir)" && pwd -P)
}

slot_status() {  # <project> <slot> [root]
  local project=$1 slot=$2 root=${3:-}
  (cd "$project" && TREEHOUSE_ROOT='' treehouse ${root:+--root "$root"} status --json 2>/dev/null) |
    jq -r --arg p "$slot" '.[] | select(.path == $p) | .status'
}

test_real_treehouse_pools_and_teardown_stay_per_home() {
  local user_home root legacy_root main_slot mate_slot legacy_slot out status fakebin
  if ! command -v treehouse >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    echo "skip: treehouse or jq not installed; real per-home pool check not run"
    return 0
  fi
  make_homes real
  user_home="$CASE_DIR/user-home"
  mkdir -p "$user_home"
  root=$(home_root "$CASE_DIR/mate" "$user_home")
  legacy_root="$CASE_DIR/mate/state/treehouse"
  # Leasing selects the pool exactly as the spawn's interactive get does.
  main_slot=$(cd "$CASE_DIR/main/projects/proj" &&
    HOME="$user_home" TREEHOUSE_ROOT='' treehouse get --lease --no-fetch 2>/dev/null) ||
    fail "the main home could not lease from the default pool"
  mate_slot=$(cd "$CASE_DIR/mate/projects/proj" &&
    HOME="$user_home" TREEHOUSE_ROOT='' treehouse --root "$root" get --lease --no-fetch 2>/dev/null) ||
    fail "the secondmate home could not lease from its own pool"
  # A slot allocated under the earlier in-home root must still return to its pool.
  legacy_slot=$(cd "$CASE_DIR/mate/projects/proj" &&
    HOME="$user_home" TREEHOUSE_ROOT='' treehouse --root "$legacy_root" get --lease --no-fetch 2>/dev/null) ||
    fail "the secondmate home could not lease from the earlier in-home pool"
  case "$legacy_slot" in "$legacy_root/"*) ;; *) fail "legacy slot left the in-home root: $legacy_slot" ;; esac
  case "$main_slot" in "$user_home/.treehouse/"*) ;; *) fail "main slot left the default pool: $main_slot" ;; esac
  case "$mate_slot" in "$root/"*) ;; *) fail "secondmate slot left its own root: $mate_slot" ;; esac
  assert_equals "$(common_dir "$CASE_DIR/mate/projects/proj")" "$(common_dir "$mate_slot")" \
    "the secondmate slot is not a worktree of the secondmate's own clone"
  assert_equals "$(common_dir "$CASE_DIR/main/projects/proj")" "$(common_dir "$main_slot")" \
    "the main slot is not a worktree of the main home's clone"
  FM_HOME="$CASE_DIR/mate" bash -c '. "$1"; fm_treehouse_pool_slot "$2" "$3"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$CASE_DIR/mate/projects/proj" "$mate_slot" ||
    fail "the slot-ownership check did not recognize the secondmate's own pool slot"

  fm_write_meta "$CASE_DIR/mate/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" "endpoint_task_id=task-x1" "worktree=$mate_slot" \
    "project=$CASE_DIR/mate/projects/proj" "kind=ship" "mode=local-only" \
    "spawn_gen=home-pool-task-x1"
  fakebin=$(fm_fakebin "$CASE_DIR/teardown")
  fm_fake_exit0 "$fakebin" tmux gh gh-axi
  fm_test_fake_no_mistakes "$fakebin"
  out=$(HOME="$user_home" TREEHOUSE_ROOT='' FM_HOME="$CASE_DIR/mate" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$CASE_DIR/mate/state" FM_DATA_OVERRIDE="$CASE_DIR/mate/data" \
    FM_CONFIG_OVERRIDE="$CASE_DIR/mate/config" PATH="$fakebin:$PATH" \
    "$ROOT/bin/fm-teardown.sh" task-x1 2>&1)
  status=$?
  expect_code 0 "$status" "the secondmate task cleanup should succeed"$'\n'"$out"
  assert_equals available "$(slot_status "$CASE_DIR/mate/projects/proj" "$mate_slot" "$root")" \
    "cleanup did not return the secondmate slot to its own pool"
  assert_equals leased "$(HOME="$user_home" slot_status "$CASE_DIR/main/projects/proj" "$main_slot")" \
    "cleanup of the secondmate task disturbed the main home's pool"

  fm_write_meta "$CASE_DIR/mate/state/task-x2.meta" \
    "window=firstmate:fm-task-x2" "endpoint_task_id=task-x2" "worktree=$legacy_slot" \
    "project=$CASE_DIR/mate/projects/proj" "kind=ship" "mode=local-only" \
    "spawn_gen=home-pool-task-x2"
  out=$(HOME="$user_home" TREEHOUSE_ROOT='' FM_HOME="$CASE_DIR/mate" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$CASE_DIR/mate/state" FM_DATA_OVERRIDE="$CASE_DIR/mate/data" \
    FM_CONFIG_OVERRIDE="$CASE_DIR/mate/config" PATH="$fakebin:$PATH" \
    "$ROOT/bin/fm-teardown.sh" task-x2 2>&1)
  status=$?
  expect_code 0 "$status" "cleanup of a slot from the earlier in-home pool should succeed"$'\n'"$out"
  assert_equals available "$(slot_status "$CASE_DIR/mate/projects/proj" "$legacy_slot" "$legacy_root")" \
    "cleanup did not return a slot from the earlier in-home pool to that pool"
  (cd "$CASE_DIR/main/projects/proj" && HOME="$user_home" treehouse return --force "$main_slot" >/dev/null 2>&1) || true
  pass "real treehouse keeps each home's slots in its own clone's pool and cleanup returns them there"
}

test_main_home_keeps_the_default_pool
test_secondmate_home_gets_its_own_pool
test_worktree_of_another_clone_is_refused
test_secondmate_root_sits_outside_every_firstmate_home
test_real_treehouse_pools_and_teardown_stay_per_home

echo "# all fm-treehouse-home-pool tests passed"
