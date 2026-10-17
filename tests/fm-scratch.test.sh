#!/usr/bin/env bash
# tests/fm-scratch.test.sh - bin/fm-scratch.sh creates a private per-task
# scratch directory under $HOME/.cache/fm-scratch and removes only one its own
# home created.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCRATCH="$ROOT/bin/fm-scratch.sh"
# tests/lib.sh roots every test's scratch at FM_SCRATCH_ROOT; this suite clears
# it to exercise the default $HOME/.cache/fm-scratch root against a throwaway
# HOME, and sets it again only where the override itself is under test.
unset FM_SCRATCH_ROOT
TMP_ROOT=$(fm_test_tmproot fm-scratch)

mode_of() {
  case "$(uname -s)" in Darwin) stat -f '%Lp' "$1" ;; *) stat -c '%a' "$1" ;; esac
}

# make_world <name>: echoes "<user-home>|<home-a>|<home-b>".
make_world() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/user-home" "$dir/home-a" "$dir/home-b"
  printf '%s\n' "$dir/user-home|$dir/home-a|$dir/home-b"
}

read_world() {
  IFS='|' read -r USER_HOME HOME_A HOME_B <<EOF
$1
EOF
}

scratch() {  # <fm-home> <args...>
  local home=$1
  shift
  HOME="$USER_HOME" FM_HOME="$home" "$SCRATCH" "$@" 2>&1
}

test_create_prints_a_private_directory() {
  local out status want
  read_world "$(make_world create)"
  out=$(scratch "$HOME_A" create task-a1)
  status=$?
  expect_code 0 "$status" "create should succeed: $out"
  want="$USER_HOME/.cache/fm-scratch/task-a1"
  assert_equals "$want" "$out" "create should print the task's scratch directory"
  [ -d "$want" ] || fail "create did not make $want"
  assert_equals 700 "$(mode_of "$want")" "the task scratch directory must be mode 0700"
  assert_equals 700 "$(mode_of "$USER_HOME/.cache/fm-scratch")" "the scratch root must be mode 0700"
  assert_equals "$want" "$(scratch "$HOME_A" path task-a1)" "path should print the same directory"
  pass "create makes a 0700 directory under ~/.cache/fm-scratch and prints it"
}

test_create_reuses_its_own_directory() {
  local out status dir
  read_world "$(make_world reuse)"
  dir=$(scratch "$HOME_A" create task-a1) || fail "first create failed: $dir"
  printf 'kept\n' > "$dir/copy.txt"
  chmod 755 "$dir"
  out=$(scratch "$HOME_A" create task-a1)
  status=$?
  expect_code 0 "$status" "a second create from the same home should succeed: $out"
  assert_equals "$dir" "$out" "a second create should print the same directory"
  assert_equals kept "$(cat "$dir/copy.txt")" "a second create must keep the existing scratch content"
  assert_equals 700 "$(mode_of "$dir")" "a reused directory must be tightened back to 0700"
  pass "create from the owning home reuses the directory, keeps its content, and re-tightens it"
}

test_other_home_cannot_take_or_remove_it() {
  local out status dir
  read_world "$(make_world cross-home)"
  dir=$(scratch "$HOME_A" create task-a1) || fail "create failed: $dir"
  printf 'mine\n' > "$dir/copy.txt"
  out=$(scratch "$HOME_B" create task-a1)
  status=$?
  expect_code 1 "$status" "another home's create of the same task id must refuse: $out"
  out=$(scratch "$HOME_B" remove task-a1)
  status=$?
  expect_code 1 "$status" "another home's remove of the same task id must refuse: $out"
  assert_equals mine "$(cat "$dir/copy.txt")" "another home must not touch the scratch content"
  pass "a second home with an equal task id can neither reuse nor remove the first home's scratch"
}

test_remove_deletes_only_the_task_directory() {
  local out status dir sibling outside
  read_world "$(make_world remove)"
  dir=$(scratch "$HOME_A" create task-a1) || fail "create failed: $dir"
  sibling=$(scratch "$HOME_A" create task-b2) || fail "sibling create failed: $sibling"
  outside="$TMP_ROOT/remove/outside"
  mkdir -p "$outside"
  printf 'precious\n' > "$outside/file"
  ln -s "$outside" "$dir/link-out"
  printf 'x\n' > "$dir/copy.txt"
  out=$(scratch "$HOME_A" remove task-a1)
  status=$?
  expect_code 0 "$status" "remove should succeed: $out"
  [ ! -e "$dir" ] || fail "remove left $dir in place"
  [ -d "$sibling" ] || fail "remove deleted a sibling task's scratch"
  assert_equals precious "$(cat "$outside/file")" "remove must not follow a symlink out of the scratch directory"
  out=$(scratch "$HOME_A" remove task-a1)
  status=$?
  expect_code 0 "$status" "removing an absent scratch directory should be a no-op: $out"
  pass "remove deletes the task directory only, never through a symlink, and is idempotent"
}

test_unsafe_directories_are_refused() {
  local out status target
  read_world "$(make_world unsafe)"
  mkdir -p "$USER_HOME/.cache/fm-scratch"
  chmod 700 "$USER_HOME/.cache/fm-scratch"
  target="$TMP_ROOT/unsafe/elsewhere"
  mkdir -p "$target"
  printf 'precious\n' > "$target/file"
  ln -s "$target" "$USER_HOME/.cache/fm-scratch/task-a1"
  out=$(scratch "$HOME_A" create task-a1)
  status=$?
  expect_code 1 "$status" "create must refuse a symlinked task directory: $out"
  out=$(scratch "$HOME_A" remove task-a1)
  status=$?
  expect_code 1 "$status" "remove must refuse a symlinked task directory: $out"
  assert_equals precious "$(cat "$target/file")" "a refused symlink target must be untouched"

  mkdir -p "$USER_HOME/.cache/fm-scratch/task-c3"
  printf 'unowned\n' > "$USER_HOME/.cache/fm-scratch/task-c3/file"
  out=$(scratch "$HOME_A" create task-c3)
  status=$?
  expect_code 1 "$status" "create must refuse a nonempty directory with no owner record: $out"
  out=$(scratch "$HOME_A" remove task-c3)
  status=$?
  expect_code 1 "$status" "remove must refuse a directory with no owner record: $out"
  [ -f "$USER_HOME/.cache/fm-scratch/task-c3/file" ] || fail "a refused unowned directory lost its content"
  pass "symlinked or unowned scratch directories are refused rather than reused or removed"
}

test_invalid_input_is_refused() {
  local out status id
  read_world "$(make_world invalid)"
  for id in '' '..' '.hidden' 'a/b' 'a b'; do
    out=$(scratch "$HOME_A" create "$id")
    status=$?
    expect_code 2 "$status" "create must refuse task id '$id': $out"
  done
  out=$(HOME="$USER_HOME" FM_HOME='' "$SCRATCH" create task-a1 2>&1)
  status=$?
  expect_code 1 "$status" "create must refuse without FM_HOME: $out"
  [ ! -e "$USER_HOME/.cache/fm-scratch/task-a1" ] || fail "a refused create still made a directory"
  pass "invalid task ids and a missing FM_HOME are refused"
}

test_scratch_root_override() {
  local out status root
  read_world "$(make_world override)"
  root="$TMP_ROOT/override/custom-root"
  out=$(FM_SCRATCH_ROOT="$root" scratch "$HOME_A" create task-a1)
  status=$?
  expect_code 0 "$status" "create under FM_SCRATCH_ROOT should succeed: $out"
  assert_equals "$root/task-a1" "$out" "FM_SCRATCH_ROOT should replace the default root"
  [ ! -e "$USER_HOME/.cache/fm-scratch" ] || fail "an overridden root still created the default root"
  out=$(FM_SCRATCH_ROOT="$root" scratch "$HOME_A" remove task-a1)
  status=$?
  expect_code 0 "$status" "remove under FM_SCRATCH_ROOT should succeed: $out"
  [ ! -e "$root/task-a1" ] || fail "remove under FM_SCRATCH_ROOT left the directory"
  out=$(FM_SCRATCH_ROOT=relative/root scratch "$HOME_A" create task-a1)
  status=$?
  expect_code 1 "$status" "a relative FM_SCRATCH_ROOT must be refused: $out"
  pass "an absolute FM_SCRATCH_ROOT replaces the default root and a relative one is refused"
}

test_create_prints_a_private_directory
test_create_reuses_its_own_directory
test_scratch_root_override
test_other_home_cannot_take_or_remove_it
test_remove_deletes_only_the_task_directory
test_unsafe_directories_are_refused
test_invalid_input_is_refused
