#!/usr/bin/env bash
# Home-local CI incident contract shared by spawn, park and lane capacity.
# config/ci-down-projects declares operator-confirmed outages as literal
# <project clone basename><TAB><GitHub required check name> lines. Repeat
# the project for each affected check. Empty lines and lines without a tab
# carry no declaration. Remove the incident's lines once CI can run again.
# fm-park.sh verifies the actual PR and its current required checks.
#
# Requires fm_meta_get from bin/fm-backend.sh for the park record readers.

fm_ci_down_checks() {  # <config-dir> <project-dir>
  local project=${2##*/} line file="$1/ci-down-projects"
  [ -n "$project" ] && [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$project"$'\t'?*) printf '%s\n' "${line#*$'\t'}" ;;
    esac
  done < "$file"
}

fm_ci_park_stopped() {  # <task-meta>
  local meta=$1 rec="${1%.meta}.review-park" pr
  [ -f "$rec" ] && [ "$(fm_meta_get "$rec" ci_down)" = 1 ] || return 1
  [ -z "$(fm_meta_get "$rec" pending)$(fm_meta_get "$rec" resuming)$(fm_meta_get "$rec" resume_error)" ] || return 1
  pr=$(fm_meta_get "$rec" pr)
  [ -n "$pr" ] && [ "$pr" = "$(fm_meta_get "$meta" pr)" ]
}

fm_ci_down_at_limit() {  # <config-dir> <state-dir> <project-dir>
  local checks meta rec pr seen='' count=0
  checks=$(fm_ci_down_checks "$1" "$3") || return 2
  [ -n "$checks" ] || return 1
  for meta in "$2"/*.meta; do
    rec="${meta%.meta}.review-park"
    [ -f "$rec" ] && [ ! -e "${meta%.meta}.review-park-land" ] &&
      [ ! -e "$2/.review-park-closed-$(basename "$meta" .meta)" ] || continue
    [ "$(fm_meta_get "$meta" project)" = "$3" ] || continue
    fm_ci_park_stopped "$meta" || continue
    [ -f "${meta%.meta}.check.sh" ] || continue
    # If the configured incident changes, old park evidence does not count.
    grep -Fqx -- "$(fm_meta_get "$rec" ci_check)" <<< "$checks" || continue
    pr=$(fm_meta_get "$rec" pr)
    case "$seen" in *$'\n'"$pr"$'\n'*) continue ;; esac
    seen="$seen"$'\n'"$pr"$'\n'
    count=$((count + 1))
    [ "$count" -lt 3 ] || return 0
  done
  return 1
}
