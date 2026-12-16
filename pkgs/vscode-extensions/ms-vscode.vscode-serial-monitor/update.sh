#!/usr/bin/env bash

# Package configuration: change only this section when copying this template.
PUBLISHER="ms-vscode"
EXTENSION="vscode-serial-monitor"
# End configuration.

# Template body: keep identical within this updater family.
# Requires Bash 4.3+, curl, jq, nix and GNU coreutils.
# Usage: bash update.sh [--commit] [--force] [--no-cache] [sources.json]; relative arguments use the caller's cwd.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../scripts/lib/update-common.sh"
require curl jq nix sha256sum awk stat
update_parse_args "$@"
TARGET_FILE=$(realpath -- "${UPDATE_TARGET:-$SCRIPT_DIR/sources.json}")
[[ -f $TARGET_FILE ]] || fail "Target file not found: $TARGET_FILE"
TARGET_DIR=$(dirname -- "$TARGET_FILE")
update_check_commit "$TARGET_FILE"
UPDATE_TMP=$(mktemp -d "$TARGET_DIR/.update.XXXXXX")
WORK_FILE=$UPDATE_TMP/sources.json
cleanup() {
  local status=$?
  trap - EXIT
  update_abort_active
  rm -rf -- "$UPDATE_TMP"
  if ((status)); then log 31 "Update failed: $TARGET_FILE" >&2; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

validate_sources() {
  jq -e 'type == "object" and all(to_entries[];
    (.key | test("^(universal|linux-x64|linux-arm64)$")) and
    (.value | type == "object" and
      (.version | type == "string" and test("^[0-9]+(\\.[0-9]+)*$")) and
      (.hash | type == "string" and test("^sha256-[A-Za-z0-9+/]{43}=$"))))' "$1" >/dev/null
}
validate_sources "$TARGET_FILE" || fail "Invalid sources JSON: $TARGET_FILE"
printf '{}\n' >"$WORK_FILE"
log 36 "Checking updates: $PUBLISHER.$EXTENSION"
request=$(jq -n --arg id "$PUBLISHER.$EXTENSION" '{filters:[{criteria:[{filterType:7,value:$id}]}],flags:17}')
update_http \
  -X POST 'https://marketplace.visualstudio.com/_apis/public/gallery/extensionquery' \
  -H 'Content-Type: application/json' -H 'Accept: application/json;api-version=3.0-preview.1' \
  -d "$request" >"$UPDATE_TMP/response.json"
jq -e --arg id "$PUBLISHER.$EXTENSION" '
  .results[0].extensions[0] |
  ((.publisher.publisherName + "." + .extensionName | ascii_downcase) == ($id | ascii_downcase)) and
  (.versions | type == "array" and length > 0) and
  all(.versions[]; (.version | type == "string" and test("^[0-9]+(\\.[0-9]+)*$")))
' "$UPDATE_TMP/response.json" >/dev/null || fail "Invalid Marketplace response"

HOST_PLATFORM=$(update_host_vscode_platform)

# Update all Marketplace targets supported by this repository
for platform in universal linux-x64 linux-arm64; do
  version=$(jq -r --arg platform "$platform" '
    [.results[0].extensions[0].versions[] |
      select((.targetPlatform // "universal") == $platform) |
      select(any(.properties[]?; .key == "Microsoft.VisualStudio.Code.PreRelease" and .value == "true") | not)] |
    sort_by(.version | split(".") | map(tonumber)) | last | .version // empty
  ' "$UPDATE_TMP/response.json")
  if [[ -z $version ]]; then
    log 33 "$platform: no stable release"
    continue
  fi
  hash=""
  if ((! UPDATE_FORCE)); then
    hash=$(jq -r --arg platform "$platform" --arg version "$version" \
      '.[$platform] | select(.version == $version) | .hash // empty' "$TARGET_FILE")
  fi
  if [[ -n $hash ]]; then
    log 32 "$platform: $version (hash unchanged)"
  else
    platform_query=""
    [[ $platform == universal ]] || platform_query="?targetPlatform=$platform"
    url="https://$PUBLISHER.gallery.vsassets.io/_apis/public/gallery/publisher/$PUBLISHER/extension/$EXTENSION/$version/assetbyname/Microsoft.VisualStudio.Services.VSIXPackage$platform_query"
    store_name=""
    if [[ $platform == "$HOST_PLATFORM" || $platform == universal ]]; then
      store_name="$PUBLISHER-$EXTENSION.vsix"
    fi
    log 36 "$platform: $version (downloading)"
    hash=$(update_prefetch "$url" flat "$store_name")
  fi
  jq --arg platform "$platform" --arg version "$version" --arg hash "$hash" \
    '.[$platform] = {version: $version, hash: $hash}' "$WORK_FILE" >"$UPDATE_TMP/next.json"
  mv -- "$UPDATE_TMP/next.json" "$WORK_FILE"
done
validate_sources "$WORK_FILE" || fail "Invalid generated sources JSON"
for platform in linux-x64 linux-arm64; do
  jq -e --arg platform "$platform" 'has($platform) or has("universal")' "$WORK_FILE" >/dev/null ||
    fail "No stable release compatible with $platform"
done
jq -S . "$WORK_FILE" >"$UPDATE_TMP/sorted.json"
jq -S . "$TARGET_FILE" >"$UPDATE_TMP/previous.json"
if cmp -s -- "$UPDATE_TMP/sorted.json" "$UPDATE_TMP/previous.json"; then
  update_cache_clear_used
  log 32 "Already up to date: $TARGET_FILE"
else
  update_check_commit "$TARGET_FILE"
  old_version=$(update_sources_version "$TARGET_FILE")
  new_version=$(update_sources_version "$WORK_FILE")
  chmod --reference="$TARGET_FILE" "$UPDATE_TMP/sorted.json"
  mv -f -- "$UPDATE_TMP/sorted.json" "$TARGET_FILE"
  update_cache_clear_used
  log 32 "Updated: $TARGET_FILE"
  update_git_commit "vscode-extensions.$PUBLISHER.$EXTENSION" "$old_version" "$new_version" "$TARGET_FILE"
fi
