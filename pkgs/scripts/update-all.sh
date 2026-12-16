#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PKGS_DIR=$(cd -- "$SCRIPT_DIR/.." && pwd)
source "$SCRIPT_DIR/lib/update-common.sh"

usage() {
  printf '%s\n' "Usage: bash update-all.sh [--commit] [--force] [--no-cache] [package ...]"
}

UPDATE_ARGS=()
FILTERS=()
while (($#)); do
  case "$1" in
  --commit | --force | --no-cache) UPDATE_ARGS+=("$1") ;;
  -h | --help)
    usage
    exit 0
    ;;
  --)
    shift
    FILTERS+=("$@")
    break
    ;;
  -*)
    usage >&2
    exit 1
    ;;
  *) FILTERS+=("$1") ;;
  esac
  shift
done

SUCCESSFUL=()
FAILED=()
SKIPPED=()
RUN_SCRIPTS=()
RUN_PACKAGES=()
RUN_DIRS=()

log '1;36' "Nix Packages Multi-Update Manager"
log 2 "Working Directory: $PKGS_DIR"

# Materialize discovery first so a find/sort failure is not silently ignored
SCRIPT_LIST=$(mktemp)
trap 'rm -f -- "$SCRIPT_LIST"' EXIT
find "$PKGS_DIR" -mindepth 2 -type f -name update.sh -not -path '*/.*/*' -print0 |
  sort -z >"$SCRIPT_LIST"

while IFS= read -r -d '' update_script; do
  pkg_dir=$(dirname -- "$update_script")
  package=${pkg_dir#"$PKGS_DIR/"}
  if ((${#FILTERS[@]} > 0)); then
    matched=0
    for f in "${FILTERS[@]}"; do
      if [[ $package == "$f" || $package == *"$f"* ]]; then
        matched=1
        break
      fi
    done
    ((matched)) || continue
  fi

  if [[ -f $pkg_dir/.ignore ]]; then
    log 33 "Skipping: $package (.ignore)"
    SKIPPED+=("$package")
    continue
  fi

  RUN_SCRIPTS+=("$update_script")
  RUN_PACKAGES+=("$package")
  RUN_DIRS+=("$pkg_dir")
done <"$SCRIPT_LIST"

if ((${#FILTERS[@]} > 0 && ${#RUN_SCRIPTS[@]} == 0 && ${#SKIPPED[@]} == 0)); then
  fail "No matching packages for filter: ${FILTERS[*]}"
fi

total=${#RUN_SCRIPTS[@]}
all_start=$SECONDS

for i in "${!RUN_SCRIPTS[@]}"; do
  idx=$((i + 1))
  update_script=${RUN_SCRIPTS[i]}
  package=${RUN_PACKAGES[i]}
  pkg_dir=${RUN_DIRS[i]}
  pkg_start=$SECONDS

  printf '\n'
  log '1;36' "[$idx/$total] Running update: $package"
  # Bash deliberately avoids relying on executable bits or changing them
  if (cd -- "$pkg_dir" && bash "$update_script" ${UPDATE_ARGS[@]+"${UPDATE_ARGS[@]}"}); then
    elapsed=$((SECONDS - pkg_start))
    SUCCESSFUL+=("$package")
    log 32 "[$idx/$total] Success: $package ($(update_format_elapsed "$elapsed"))"
  else
    elapsed=$((SECONDS - pkg_start))
    FAILED+=("$package")
    log 31 "[$idx/$total] Failed: $package ($(update_format_elapsed "$elapsed"))" >&2
  fi
done

total_elapsed=$((SECONDS - all_start))
printf '\n'
log '1;36' "Update Summary: ${#SUCCESSFUL[@]} successful, ${#FAILED[@]} failed, ${#SKIPPED[@]} skipped ($(update_format_elapsed "$total_elapsed"))"
for category in SUCCESSFUL FAILED SKIPPED; do
  declare -n packages=$category
  if ((${#packages[@]})); then
    case "$category" in
    SUCCESSFUL) color=32 ;;
    FAILED) color=31 ;;
    SKIPPED) color=33 ;;
    esac
    log "1;$color" "$category:"
    for package in "${packages[@]}"; do log "$color" "  - $package"; done
  fi
done

((${#FAILED[@]} == 0))
