#!/usr/bin/env bash
# fm-scratch.sh - the private per-task scratch directory a worker writes big or
# sensitive copies into instead of the shared /tmp.
#
# Usage:
#   fm-scratch.sh create <task-id>   create (or reuse) the directory and print it
#   fm-scratch.sh path <task-id>     print the directory path without creating it
#   fm-scratch.sh remove <task-id>   delete the directory if this home owns it
#
# The directory is $HOME/.cache/fm-scratch/<task-id>, on persistent disk rather
# than the size-limited tmpfs /tmp often is. An absolute FM_SCRATCH_ROOT replaces
# $HOME/.cache/fm-scratch; the test suite sets it so no test spawn writes into
# the developer's real cache. Both the fm-scratch root and the
# task directory are mode 0700 and must be real directories owned by this user;
# anything else is refused rather than reused.
# FM_HOME is required. create stamps the task directory with an owner record
# (.fm-scratch-owner, the physical FM_HOME path), refuses a directory another
# home already owns, and reuses one this home owns, so a relaunch keeps its
# scratch. remove deletes only a directory whose owner record names this home
# and is a no-op when the directory is absent, so equal task ids in two homes
# never remove each other's scratch. remove never follows a symlink and never
# touches anything outside <root>/<task-id>.
# bin/fm-spawn.sh runs create for every ship and scout launch and exports the
# printed path to the worker as FM_SCRATCH; bin/fm-teardown.sh runs remove.
set -u

fm_scratch_error() {
  echo "fm-scratch: $*" >&2
}

fm_scratch_owner_uid() {
  case "$(uname -s)" in Darwin) stat -f '%u' "$1" ;; *) stat -c '%u' "$1" ;; esac
}

# A real directory, not a symlink, owned by this user.
fm_scratch_private_dir() {
  [ -d "$1" ] && [ ! -L "$1" ] && [ "$(fm_scratch_owner_uid "$1")" = "$(id -u)" ]
}

# mkdir with 0700 when absent; otherwise require a private directory and
# tighten its mode.
fm_scratch_ensure_dir() {
  local dir=$1
  if (umask 077 && mkdir "$dir") 2>/dev/null; then
    return 0
  fi
  fm_scratch_private_dir "$dir" || {
    fm_scratch_error "refusing '$dir': not a real directory owned by this user"
    return 1
  }
  chmod 700 "$dir"
}

cmd=${1:-}
id=${2:-}
case "$cmd" in
  create | path | remove) ;;
  *)
    fm_scratch_error "usage: fm-scratch.sh <create|path|remove> <task-id>"
    exit 2
    ;;
esac
case "$id" in
  '' | .* | *[!A-Za-z0-9._-]*)
    fm_scratch_error "invalid task id '$id'"
    exit 2
    ;;
esac
if [ -n "${FM_SCRATCH_ROOT:-}" ]; then
  case "$FM_SCRATCH_ROOT" in
    /*) ROOT=$FM_SCRATCH_ROOT ;;
    *)
      fm_scratch_error "FM_SCRATCH_ROOT must be an absolute path"
      exit 1
      ;;
  esac
elif [ -n "${HOME:-}" ]; then
  ROOT="$HOME/.cache/fm-scratch"
else
  fm_scratch_error "HOME is not set"
  exit 1
fi
DIR="$ROOT/$id"
if [ "$cmd" = path ]; then
  printf '%s\n' "$DIR"
  exit 0
fi
[ -n "${FM_HOME:-}" ] || {
  fm_scratch_error "FM_HOME is not set"
  exit 1
}
OWNER=$(cd "$FM_HOME" 2>/dev/null && pwd -P) || {
  fm_scratch_error "FM_HOME '$FM_HOME' is not a directory"
  exit 1
}
OWNER_FILE="$DIR/.fm-scratch-owner"

case "$cmd" in
  create)
    mkdir -p "$(dirname "$ROOT")" || exit 1
    fm_scratch_ensure_dir "$ROOT" || exit 1
    fm_scratch_ensure_dir "$DIR" || exit 1
    if [ -e "$OWNER_FILE" ] || [ -L "$OWNER_FILE" ]; then
      if [ -L "$OWNER_FILE" ] || [ ! -f "$OWNER_FILE" ] ||
        [ "$(cat "$OWNER_FILE")" != "$OWNER" ]; then
        fm_scratch_error "refusing '$DIR': it belongs to another firstmate home or task"
        exit 1
      fi
    elif [ -n "$(ls -A "$DIR")" ]; then
      fm_scratch_error "refusing '$DIR': it already holds files with no owner record"
      exit 1
    else
      (umask 077 && printf '%s\n' "$OWNER" >"$OWNER_FILE") || exit 1
    fi
    printf '%s\n' "$DIR"
    ;;
  remove)
    if [ ! -e "$DIR" ] && [ ! -L "$DIR" ]; then
      exit 0
    fi
    if ! fm_scratch_private_dir "$ROOT" || ! fm_scratch_private_dir "$DIR"; then
      fm_scratch_error "leaving '$DIR' in place: not a real directory owned by this user"
      exit 1
    fi
    if [ -L "$OWNER_FILE" ] || [ ! -f "$OWNER_FILE" ] ||
      [ "$(cat "$OWNER_FILE")" != "$OWNER" ]; then
      fm_scratch_error "leaving '$DIR' in place: its owner record does not name this firstmate home"
      exit 1
    fi
    rm -rf -- "$DIR"
    ;;
esac
