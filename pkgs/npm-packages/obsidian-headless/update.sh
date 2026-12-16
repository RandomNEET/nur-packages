#!/usr/bin/env bash

# Package configuration: change only this section when copying this template.
TARGET="default.nix"
PACKAGE="obsidian-headless"
REGISTRY="https://registry.npmjs.org"
LOCK_FILE="package-lock.json"
# End configuration.

# Template body: keep identical within the same updater family.
# Requires Bash 4.3+, curl, jq, Perl and GNU coreutils.
# Requires nix and tar; nodejs and prefetch-npm-deps run through nix.
# Usage: bash update.sh [--commit] [--force] [--no-cache] [target.nix]; relative arguments use the caller's cwd.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../scripts/lib/update-common.sh"
require curl jq perl nix tar sha256sum awk stat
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
stage_file() {
  STAGED_FILES+=("$1")
  DESTINATIONS+=("$TARGET_DIR/$2")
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
  package="npmPackages.$PACKAGE"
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

metadata=$(update_http "$REGISTRY/$PACKAGE/latest")
version=$(jq -er '.version | select(type == "string" and length > 0)' <<<"$metadata")
if ((! UPDATE_FORCE)) && [[ $(field version) == "$version" ]]; then
  log 32 "Already up to date: $TARGET_FILE ($version)"
  exit 0
fi
url=$(jq -er --arg registry "$REGISTRY/" '.dist.tarball | select(type == "string" and startswith($registry))' <<<"$metadata")
log 36 "$PACKAGE: $version (downloading)"
update_download "$url" "$UPDATE_TMP/package.tgz"
hash=$(nix hash file --sri --type sha256 "$UPDATE_TMP/package.tgz")
update_validate_hash "$hash"
nix store add --mode flat --hash-algo sha256 --name "$(basename -- "$url")" "$UPDATE_TMP/package.tgz" >/dev/null 2>&1 || true
mkdir "$UPDATE_TMP/source"
tar xzf "$UPDATE_TMP/package.tgz" -C "$UPDATE_TMP/source" --strip-components=1
(
  cd "$UPDATE_TMP/source"
  nix shell nixpkgs#nodejs -c npm install --package-lock-only --ignore-scripts
)
jq -e '.lockfileVersion and .packages' "$UPDATE_TMP/source/package-lock.json" >/dev/null
deps_hash=$(nix run nixpkgs#prefetch-npm-deps -- "$UPDATE_TMP/source/package-lock.json")
update_validate_hash "$deps_hash"
set_field version "$version"
set_field hash "$hash"
set_field npmDepsHash "$deps_hash"
stage_file "$UPDATE_TMP/source/package-lock.json" "$LOCK_FILE"
finish
