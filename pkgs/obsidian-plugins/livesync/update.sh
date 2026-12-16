#!/usr/bin/env bash

# Package configuration: change only this section when copying this template.
TARGET="default.nix"
OWNER="vrtmrz"
REPO="obsidian-livesync"
ASSETS=("main.js" "manifest.json" "styles.css")
# End configuration.

# Template body: keep identical within the same updater family.
# Requires Bash 4.3+, curl, jq, Perl and GNU coreutils.
# Source hashes require nix.
# Usage: bash update.sh [--commit] [--force] [--no-cache] [target.nix]; relative arguments use the caller's cwd.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../scripts/lib/update-common.sh"
require curl jq perl nix sha256sum awk stat
update_parse_args "$@"
TARGET_FILE=$(realpath -- "${UPDATE_TARGET:-${NIX_FILE:-$SCRIPT_DIR/$TARGET}}")
[[ -f $TARGET_FILE ]] || fail "Target file not found: $TARGET_FILE"
TARGET_DIR=$(dirname -- "$TARGET_FILE")
update_check_commit "$TARGET_FILE"
UPDATE_TMP=$(mktemp -d "$TARGET_DIR/.update.XXXXXX")
WORK_FILE=$UPDATE_TMP/default.nix
STAGED_FILES=("$WORK_FILE")
DESTINATIONS=("$TARGET_FILE")
COMMITTING=0
cleanup() {
  local status=$? i
  trap - EXIT
  update_abort_active
  if ((COMMITTING)); then
    for i in "${!DESTINATIONS[@]}"; do
      if [[ -f $UPDATE_TMP/backup/$i ]]; then
        mv -f -- "$UPDATE_TMP/backup/$i" "${DESTINATIONS[i]}" || status=1
      else
        rm -f -- "${DESTINATIONS[i]}" || status=1
      fi
    done
  fi
  rm -rf -- "$UPDATE_TMP"
  if ((status)); then log 31 "Update failed: $TARGET_FILE" >&2; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -p -- "$TARGET_FILE" "$WORK_FILE"
log 36 "Checking updates: $(basename -- "$TARGET_DIR")"
# Supply GITHUB_TOKEN through the environment, never hardcode or log it
github() {
  local headers=(-H 'Accept: application/vnd.github+json')
  if [[ -n ${GITHUB_TOKEN:-} ]]; then
    headers+=(-H "Authorization: Bearer $GITHUB_TOKEN")
  fi
  update_http "${headers[@]}" "https://api.github.com/repos/$OWNER/$REPO/$1"
}
field() {
  FIELD=$1 perl -0777 -ne '
    my @values = /^\h*\Q$ENV{FIELD}\E\h*=\h*"([^"\n]*)"\h*;/mg;
    die "Expected one literal $ENV{FIELD} assignment\n" unless @values == 1;
    print $values[0];
  ' "${2:-$WORK_FILE}"
}
set_field() {
  FIELD=$1 VALUE=$2 perl -0777 -i -pe '
    die "Unsafe assignment value\n" if $ENV{VALUE} =~ /["\n\r\\]/ or index($ENV{VALUE}, chr(36)."{") >= 0;
    my $n = s/(^\h*\Q$ENV{FIELD}\E\h*=\h*)"[^"\n]*"(\h*;)/$1."\"".$ENV{VALUE}."\"".$2/mge;
    die "Expected one $ENV{FIELD} assignment, found $n\n" unless $n == 1;
  ' "${3:-$WORK_FILE}"
}
finish() {
  local i changed=0
  for i in "${!DESTINATIONS[@]}"; do
    if ! cmp -s -- "${STAGED_FILES[i]}" "${DESTINATIONS[i]}"; then changed=1; fi
  done
  if ((! changed)); then
    update_cache_clear_used
    log 32 "Already up to date: $TARGET_FILE"
    return
  fi
  update_check_commit "${DESTINATIONS[@]}"
  local old_version new_version package
  old_version=$(field version "$TARGET_FILE")
  new_version=$(field version "$WORK_FILE")
  package="obsidianPlugins.livesync"
  mkdir "$UPDATE_TMP/backup"
  for i in "${!DESTINATIONS[@]}"; do
    if [[ -f ${DESTINATIONS[i]} ]]; then cp -p -- "${DESTINATIONS[i]}" "$UPDATE_TMP/backup/$i"; fi
  done
  COMMITTING=1
  for i in "${!DESTINATIONS[@]}"; do mv -f -- "${STAGED_FILES[i]}" "${DESTINATIONS[i]}"; done
  COMMITTING=0
  update_cache_clear_used
  log 32 "Updated: $TARGET_FILE"
  update_git_commit "$package" "$old_version" "$new_version" "${DESTINATIONS[@]}"
}

metadata=$(github releases/latest)
tag=$(jq -er '.tag_name | select(type == "string" and length > 0)' <<<"$metadata")
old_version=$(field version "$TARGET_FILE")
if ((! UPDATE_FORCE)) && [[ $tag == "$old_version" ]]; then
  log 32 "Already up to date: $TARGET_FILE ($tag)"
  exit 0
fi
# Existing URLs interpolate version verbatim, including any v prefix
set_field version "$tag"
tag_url=$(jq -rn --arg tag "$tag" '$tag | @uri')
for asset in "${ASSETS[@]}"; do
  log 36 "$asset: $tag (downloading)"
  hash=$(update_prefetch "https://github.com/$OWNER/$REPO/releases/download/$tag_url/$asset" flat "$asset")
  ASSET=$asset VALUE=$hash perl -0777 -i -pe '
    my $n = s{(url\h*=\h*"[^"\n]*/\Q$ENV{ASSET}\E";\s*(?:sha256|hash)\h*=\h*)"[^"\n]*"}{$1."\"".$ENV{VALUE}."\""}ge;
    die "Expected one hash for $ENV{ASSET}, found $n\n" unless $n == 1;
  ' "$WORK_FILE"
done
finish
