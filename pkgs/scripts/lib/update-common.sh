#!/usr/bin/env bash

# Shared helpers for package update scripts
# Requires Bash 4.3+, curl, jq, nix and GNU coreutils

_UPDATE_ACTIVE_PID=""
_UPDATE_USED_HASH_KEYS=()

# Color only terminal output; NO_COLOR disables it explicitly
log() {
  local color=$1
  shift
  if [[ -t 1 && ${TERM:-} != dumb && -z ${NO_COLOR:-} ]]; then
    printf '\033[%sm%s\033[0m\n' "$color" "$*"
  else
    printf '%s\n' "$*"
  fi
}

_log_err() {
  local color=$1
  shift
  if [[ -t 2 && ${TERM:-} != dumb && -z ${NO_COLOR:-} ]]; then
    printf '\033[%sm%s\033[0m\n' "$color" "$*" >&2
  else
    printf '%s\n' "$*" >&2
  fi
}

fail() {
  _log_err 31 "Error: $*"
  exit 1
}

require() {
  local command
  for command in "$@"; do
    command -v "$command" >/dev/null || fail "Required command not found: $command"
  done
}

update_validate_hash() {
  [[ $1 =~ ^sha256-[A-Za-z0-9+/]{43}=$ ]] || fail "Invalid SHA-256 SRI hash"
}

update_host_vscode_platform() {
  case "$(uname -m)" in
  x86_64) printf 'linux-x64\n' ;;
  aarch64 | arm64) printf 'linux-arm64\n' ;;
  *) printf '\n' ;;
  esac
}

update_format_bytes() {
  awk -v b="${1:-0}" 'BEGIN {
		if (b < 0) b = 0
		if (b < 1024) printf "%d B", b
		else if (b < 1048576) printf "%.1f KiB", b / 1024
		else if (b < 1073741824) printf "%.1f MiB", b / 1048576
		else printf "%.2f GiB", b / 1073741824
	}'
}

update_format_duration() {
  local sec=${1:-0}
  ((sec < 0)) && sec=0
  local h=$((sec / 3600))
  local m=$(((sec % 3600) / 60))
  local s=$((sec % 60))
  if ((h > 0)); then
    printf '%d:%02d:%02d' "$h" "$m" "$s"
  else
    printf '%02d:%02d' "$m" "$s"
  fi
}

update_format_elapsed() {
  local sec=${1:-0}
  ((sec < 0)) && sec=0
  local h=$((sec / 3600))
  local m=$(((sec % 3600) / 60))
  local s=$((sec % 60))
  if ((h > 0)); then
    printf '%dh %02dm %02ds' "$h" "$m" "$s"
  elif ((m > 0)); then
    printf '%dm %02ds' "$m" "$s"
  else
    printf '%ds' "$s"
  fi
}

# Parse shared updater options
update_parse_args() {
  UPDATE_COMMIT=0
  UPDATE_FORCE=0
  UPDATE_NO_CACHE=${UPDATE_NO_CACHE:-0}
  UPDATE_CACHE_DIR=${UPDATE_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/nur-pkg-update}
  UPDATE_TARGET=''
  local positional=0
  while (($#)); do
    case "$1" in
    --commit) UPDATE_COMMIT=1 ;;
    --force) UPDATE_FORCE=1 ;;
    --no-cache) UPDATE_NO_CACHE=1 ;;
    --)
      shift
      (($# <= 1 && positional == 0)) || fail 'Expected at most one target file'
      if (($#)); then UPDATE_TARGET=$1; fi
      break
      ;;
    -*) fail "Unknown option: $1" ;;
    *)
      ((positional == 0)) || fail 'Expected at most one target file'
      UPDATE_TARGET=$1
      positional=1
      ;;
    esac
    shift
  done
}

# Require clean tracked targets before committing
update_check_commit() {
  ((UPDATE_COMMIT)) || return 0
  command -v git >/dev/null || fail 'Required command not found: git'
  local file root
  root=$(git -C "$TARGET_DIR" rev-parse --show-toplevel) || fail 'Target is not in a Git repository'
  for file in "$@"; do
    [[ $file == "$root/"* ]] || fail "Target is outside the Git repository: $file"
    git -C "$root" --literal-pathspecs ls-files --error-unmatch -- "$file" >/dev/null 2>&1 ||
      fail "Target is not tracked by Git: $file"
    [[ -z $(git -C "$root" --literal-pathspecs status --porcelain -- "$file") ]] ||
      fail "Target has uncommitted changes: $file"
  done
}

update_git_commit() {
  ((UPDATE_COMMIT)) || return 0
  local package=$1 old=$2 new=$3
  shift 3
  local message="$package: $old -> $new"
  if [[ $old == "$new" ]]; then message="$package: update sources"; fi
  git -C "$TARGET_DIR" --literal-pathspecs commit --only \
    -m "$message" -- "$@" ||
    fail 'Git commit failed; updated files have been retained'
}

update_sources_version() {
  jq -r '[.[].version] | unique | sort_by(split(".") | map(tonumber)) | join(", ")' "$1"
}

# Terminate active background curl process and clear TTY progress line
update_abort_active() {
  local pid=$_UPDATE_ACTIVE_PID
  if [[ -z $pid && -n ${UPDATE_TMP:-} && -f $UPDATE_TMP/active.pid ]]; then
    pid=$(<"$UPDATE_TMP/active.pid")
    rm -f -- "$UPDATE_TMP/active.pid"
  fi
  if [[ -n $pid ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    _UPDATE_ACTIVE_PID=""
    if [[ -t 2 && ${TERM:-} != dumb ]]; then
      printf '\r\033[K' >&2
    fi
  fi
}

# Resilient API request helper
update_http() {
  curl --fail --silent --show-error --location \
    --connect-timeout "${UPDATE_CONNECT_TIMEOUT:-15}" \
    --max-time "${UPDATE_API_TIMEOUT:-60}" \
    --speed-limit 1 \
    --speed-time "${UPDATE_API_STALL_TIME:-20}" \
    --retry "${UPDATE_API_RETRIES:-4}" \
    --retry-delay 2 \
    --retry-max-time 120 \
    --retry-all-errors \
    --keepalive-time 20 \
    "$@"
}

# Parse final non-proxy non-1xx HTTP response header block
_update_parse_headers() {
  local hdr_file=$1
  if [[ ! -s $hdr_file ]]; then
    printf '0 0 none\n'
    return
  fi
  awk '
	{
		sub(/\r$/, "")
		if ($0 ~ /^HTTP\/[0-9.]+[[:space:]]+[0-9]{3}/) {
			low = tolower($0)
			if ($2 ~ /^1/ || index(low, "connection established") > 0) {
				skip = 1
			} else {
				skip = 0
				code = $2 + 0
				cl = 0
				cr_total = 0
				ar = "none"
			}
			next
		}
		if (skip || code == 0) next
		low = tolower($0)
		if (low ~ /^content-length:[[:space:]]*[0-9]+/) {
			sub(/^[^:]*:[[:space:]]*/, "", low)
			sub(/[[:space:]]*$/, "", low)
			if (low ~ /^[0-9]+$/) cl = low + 0
		} else if (low ~ /^content-range:[[:space:]]*/) {
			sub(/^[^/]*\//, "", low)
			sub(/[[:space:]]*$/, "", low)
			if (low ~ /^[0-9]+$/) cr_total = low + 0
		} else if (low ~ /^accept-ranges:[[:space:]]*/) {
			sub(/^[^:]*:[[:space:]]*/, "", low)
			sub(/[[:space:]]*$/, "", low)
			if (low != "") ar = low
		}
	}
	END {
		total = (cr_total > 0 ? cr_total : cl)
		printf "%d %d %s\n", code, total, ar
	}' "$hdr_file"
}

_update_render_progress() {
  local cur_bytes=$1 total_bytes=$2 speed_bps=$3 elapsed_s=$4 stall_s=$5 speed_time=$6 attempt=$7 max_attempts=$8 resp_code=$9
  local width=24 fill_char="#" empty_char="-"
  local locale=${LC_ALL:-${LC_CTYPE:-${LANG:-}}}
  if [[ $locale =~ [Uu][Tt][Ff]-?8 ]]; then
    fill_char="█"
    empty_char="░"
  fi

  if (((resp_code != 200 && resp_code != 206) && cur_bytes == 0)); then
    local dur
    dur=$(update_format_duration "$elapsed_s")
    if ((attempt > 1)); then
      printf '\r\033[K  connecting... (%s, attempt %d/%d)' "$dur" "$attempt" "$max_attempts" >&2
    else
      printf '\r\033[K  connecting... (%s)' "$dur" >&2
    fi
    return
  fi

  local cur_str speed_str tail_str=""
  cur_str=$(update_format_bytes "$cur_bytes")
  speed_str="$(update_format_bytes "$speed_bps")/s"

  if ((stall_s >= 3)); then
    if [[ -z ${NO_COLOR:-} ]]; then
      tail_str=$(printf '\033[33mstalled %ds/%ds\033[0m' "$stall_s" "$speed_time")
    else
      tail_str="stalled ${stall_s}s/${speed_time}s"
    fi
  fi

  if ((total_bytes > 0)); then
    local pct_x10=$((cur_bytes * 1000 / total_bytes))
    ((pct_x10 > 1000)) && pct_x10=1000
    local filled=$((pct_x10 * width / 1000))
    local empty=$((width - filled))
    local bar="" i
    for ((i = 0; i < filled; i++)); do bar+="$fill_char"; done
    for ((i = 0; i < empty; i++)); do bar+="$empty_char"; done
    local total_str
    total_str=$(update_format_bytes "$total_bytes")
    if [[ -z $tail_str ]]; then
      if ((cur_bytes >= total_bytes)); then
        tail_str="done $(update_format_duration "$elapsed_s")"
      elif ((speed_bps > 0)); then
        local eta_s=$(((total_bytes - cur_bytes) / speed_bps))
        tail_str="ETA $(update_format_duration "$eta_s")"
      else
        tail_str="ETA --:--"
      fi
    fi
    printf '\r\033[K  [%s] %3d.%d%%  %s/%s  %10s  %s' \
      "$bar" "$((pct_x10 / 10))" "$((pct_x10 % 10))" "$cur_str" "$total_str" "$speed_str" "$tail_str" >&2
  else
    local pulse_w=5
    local span=$((width - pulse_w))
    local phase=$((elapsed_s * 2 % (span * 2)))
    local pos=$phase
    ((pos > span)) && pos=$((span * 2 - pos))
    local bar="" i
    for ((i = 0; i < pos; i++)); do bar+=" "; done
    bar+="<===>"
    for ((i = pos + pulse_w; i < width; i++)); do bar+=" "; done
    if [[ -z $tail_str ]]; then
      tail_str=$(update_format_duration "$elapsed_s")
    fi
    printf '\r\033[K  [%s]  %s  %10s  %s' "$bar" "$cur_str" "$speed_str" "$tail_str" >&2
  fi
}

# Resilient file download with live progress bar, stall detection, resume and HTTP/1.1 fallback
update_download() {
  local url=$1 dest_file=$2
  local max_attempts=${UPDATE_RETRIES:-5}
  local connect_timeout=${UPDATE_CONNECT_TIMEOUT:-15}
  local speed_limit=${UPDATE_SPEED_LIMIT:-1024}
  local speed_time=${UPDATE_SPEED_TIME:-30}
  local retry_delay=${UPDATE_RETRY_DELAY:-3}
  local use_http11=${UPDATE_HTTP11:-0}

  local dl_tmp own_tmp=0
  if [[ -n ${UPDATE_TMP:-} && -d $UPDATE_TMP ]]; then
    dl_tmp=$(mktemp -d "$UPDATE_TMP/dl.XXXXXX")
  else
    dl_tmp=$(mktemp -d)
    own_tmp=1
  fi

  local url_key part_file
  url_key=$(printf '%s' "$url" | sha256sum | cut -d' ' -f1)
  if ((UPDATE_NO_CACHE)); then
    part_file="$dl_tmp/${url_key}.part"
  else
    mkdir -p -- "$UPDATE_CACHE_DIR/downloads"
    part_file="$UPDATE_CACHE_DIR/downloads/${url_key}.part"
  fi

  local is_tty=0
  if [[ -t 2 && ${TERM:-} != dumb ]]; then
    is_tty=1
  fi

  local attempt=1 can_resume=1 range_reset_done=0
  while ((attempt <= max_attempts)); do
    local hdr_file="$dl_tmp/headers"
    local err_file="$dl_tmp/stderr"
    local code_file="$dl_tmp/http_code"
    : >"$hdr_file"
    : >"$err_file"
    : >"$code_file"

    local curl_args=(
      --fail --silent --show-error --location
      --connect-timeout "$connect_timeout"
      --speed-limit "$speed_limit"
      --speed-time "$speed_time"
      --keepalive-time 20
      --dump-header "$hdr_file"
      --output "$part_file"
      --write-out '%{http_code}'
    )
    ((use_http11)) && curl_args+=(--http1.1)

    local resuming=0
    if ((can_resume)) && [[ -s $part_file ]]; then
      curl_args+=(--continue-at -)
      resuming=1
    else
      rm -f -- "$part_file"
    fi

    local start_bytes=0
    [[ -f $part_file ]] && start_bytes=$(stat -c %s -- "$part_file" 2>/dev/null || printf '0')
    local start_ms
    start_ms=$(date +%s%3N)

    local curl_rc=0
    if ((is_tty)); then
      curl "${curl_args[@]}" "$url" >"$code_file" 2>"$err_file" &
      local curl_pid=$!
      _UPDATE_ACTIVE_PID=$curl_pid
      if [[ -n ${UPDATE_TMP:-} && -d $UPDATE_TMP ]]; then
        printf '%s\n' "$curl_pid" >"$UPDATE_TMP/active.pid"
      fi

      local resp_code=0 total_bytes=0 accept_ranges="none"
      local prev_bytes=$start_bytes stall_ticks=0
      local win_bytes=("$start_bytes") win_ms=("$start_ms")

      while kill -0 "$curl_pid" 2>/dev/null; do
        local cur_bytes=0 now_ms
        [[ -f $part_file ]] && cur_bytes=$(stat -c %s -- "$part_file" 2>/dev/null || printf '0')
        now_ms=$(date +%s%3N)

        if (((resp_code != 200 && resp_code != 206) || (total_bytes == 0 && cur_bytes == 0))) && [[ -s $hdr_file ]]; then
          read -r resp_code total_bytes accept_ranges < <(_update_parse_headers "$hdr_file")
        fi

        if ((resp_code == 200 || resp_code == 206)); then
          if ((cur_bytes == prev_bytes)); then
            ((stall_ticks += 1))
          else
            stall_ticks=0
          fi
        fi
        prev_bytes=$cur_bytes

        win_bytes+=("$cur_bytes")
        win_ms+=("$now_ms")
        if ((${#win_bytes[@]} > 7)); then
          win_bytes=("${win_bytes[@]:1}")
          win_ms=("${win_ms[@]:1}")
        fi

        local d_bytes=$((cur_bytes - win_bytes[0]))
        local d_ms=$((now_ms - win_ms[0]))
        local speed_bps=0
        if ((d_ms > 0 && d_bytes > 0)); then
          speed_bps=$((d_bytes * 1000 / d_ms))
        fi

        local elapsed_s=$(((now_ms - start_ms) / 1000))
        local stall_s=$((stall_ticks / 2))
        _update_render_progress "$cur_bytes" "$total_bytes" "$speed_bps" "$elapsed_s" "$stall_s" "$speed_time" "$attempt" "$max_attempts" "$resp_code"
        sleep 0.5 || break
      done

      wait "$curl_pid" || curl_rc=$?
      _UPDATE_ACTIVE_PID=""
      [[ -n ${UPDATE_TMP:-} ]] && rm -f -- "$UPDATE_TMP/active.pid"
    else
      curl "${curl_args[@]}" "$url" >"$code_file" 2>"$err_file" || curl_rc=$?
    fi

    if [[ -s $hdr_file ]]; then
      read -r resp_code total_bytes accept_ranges < <(_update_parse_headers "$hdr_file")
    else
      resp_code=0
      total_bytes=0
      accept_ranges="none"
    fi
    local final_bytes=0
    [[ -f $part_file ]] && final_bytes=$(stat -c %s -- "$part_file" 2>/dev/null || printf '0')

    if ((curl_rc == 0 && total_bytes > 0 && final_bytes != total_bytes)); then
      curl_rc=18
      printf 'Transferred %d of %d bytes\n' "$final_bytes" "$total_bytes" >"$err_file"
    fi

    if ((curl_rc == 0)); then
      local end_ms elapsed_ms elapsed_s avg_bps=0
      end_ms=$(date +%s%3N)
      elapsed_ms=$((end_ms - start_ms))
      elapsed_s=$((elapsed_ms / 1000))
      local transferred=$((final_bytes - start_bytes))
      ((transferred < 0)) && transferred=$final_bytes
      ((elapsed_ms > 0 && transferred > 0)) && avg_bps=$((transferred * 1000 / elapsed_ms))

      if ((is_tty)); then
        local display_total=$((total_bytes > 0 ? total_bytes : final_bytes))
        _update_render_progress "$final_bytes" "$display_total" "$avg_bps" "$elapsed_s" 0 "$speed_time" "$attempt" "$max_attempts" "$resp_code"
        printf '\n' >&2
      else
        _log_err 32 "  Downloaded $(update_format_bytes "$final_bytes") in $(update_format_elapsed "$elapsed_s") ($(update_format_bytes "$avg_bps")/s)"
      fi
      mv -f -- "$part_file" "$dest_file"
      rm -rf -- "$dl_tmp"
      return 0
    fi

    ((is_tty)) && printf '\r\033[K' >&2

    local http_code="000" err_msg=""
    [[ -s $code_file ]] && http_code=$(<"$code_file")
    [[ -s $err_file ]] && err_msg=$(tail -n 1 -- "$err_file")

    if ((resuming && ! range_reset_done)) && { ((curl_rc == 33)) || [[ $http_code == 416 ]]; }; then
      can_resume=0
      range_reset_done=1
      rm -f -- "$part_file"
      _log_err 33 "  Server does not support resume; restarting from 0"
      continue
    fi

    if ((curl_rc == 22)); then
      case "$http_code" in
      400 | 401 | 403 | 404 | 410)
        rm -rf -- "$dl_tmp"
        fail "HTTP $http_code: $url${err_msg:+ ($err_msg)}"
        ;;
      esac
    fi

    if ((resp_code == 200)) && [[ $accept_ranges != *bytes* ]]; then
      can_resume=0
      rm -f -- "$part_file"
    fi

    if ((! use_http11)) && ((curl_rc == 16 || curl_rc == 92 || (attempt >= 2 && (curl_rc == 18 || curl_rc == 28 || curl_rc == 56)))); then
      use_http11=1
    fi

    local reason=${err_msg:-curl exit $curl_rc}
    if ((attempt < max_attempts)); then
      local delay=$((retry_delay * attempt))
      ((delay > 30)) && delay=30
      local mode_note="restarting"
      ((can_resume)) && [[ -s $part_file ]] && mode_note="resuming"
      ((use_http11)) && mode_note+=", HTTP/1.1"
      _log_err 33 "  Download interrupted ($reason); retrying in ${delay}s ($attempt/$max_attempts, $mode_note)..."
      sleep "$delay"
      ((attempt += 1))
    else
      rm -rf -- "$dl_tmp"
      fail "Download failed after $max_attempts attempts: $reason ($url)"
    fi
  done

  ((own_tmp)) && rm -rf -- "$dl_tmp"
}

_update_record_hash_key() {
  local key=$1
  _UPDATE_USED_HASH_KEYS+=("$key")
  if [[ -n ${UPDATE_TMP:-} && -d $UPDATE_TMP ]]; then
    printf '%s\n' "$key" >>"$UPDATE_TMP/used-hash-keys"
  fi
}

# Download and compute Nix SRI SHA-256 hash with temporary incomplete-run cache
update_prefetch() {
  local url=$1 mode=${2:-flat} store_name=${3:-}
  local hash_key cache_file=""
  hash_key=$(printf '%s|%s' "$mode" "$url" | sha256sum | cut -d' ' -f1)
  if ((! UPDATE_NO_CACHE)); then
    cache_file="$UPDATE_CACHE_DIR/hashes/$hash_key"
    if ((! UPDATE_FORCE)) && [[ -f $cache_file ]]; then
      local cached_hash
      cached_hash=$(<"$cache_file")
      if [[ $cached_hash =~ ^sha256-[A-Za-z0-9+/]{43}=$ ]]; then
        _log_err 32 "  (reusing hash cached from previous incomplete run)"
        _update_record_hash_key "$hash_key"
        printf '%s\n' "$cached_hash"
        return 0
      fi
    fi
  fi

  local dl_tmp download_file
  if [[ -n ${UPDATE_TMP:-} && -d $UPDATE_TMP ]]; then
    dl_tmp=$(mktemp -d "$UPDATE_TMP/pf.XXXXXX")
  else
    dl_tmp=$(mktemp -d)
  fi
  download_file="$dl_tmp/asset"
  update_download "$url" "$download_file"

  local hash=""
  case "$mode" in
  flat)
    hash=$(nix hash file --sri --type sha256 "$download_file")
    update_validate_hash "$hash"
    if [[ -n $store_name ]]; then
      nix store add --mode flat --hash-algo sha256 --name "$store_name" "$download_file" >/dev/null 2>&1 || true
    fi
    ;;
  unpack)
    local encoded_path raw prefetch_args=(--unpack)
    encoded_path=$(jq -rn --arg p "$download_file" '$p | split("/") | map(@uri) | join("/")')
    [[ -n $store_name ]] && prefetch_args+=(--name "$store_name")
    if ! raw=$(nix-prefetch-url "${prefetch_args[@]}" "file://$encoded_path" 2>"$dl_tmp/nix-prefetch.err"); then
      cat -- "$dl_tmp/nix-prefetch.err" >&2 || true
      rm -rf -- "$dl_tmp"
      fail "Failed to unpack and hash archive: $url"
    fi
    [[ -n $raw ]] || {
      rm -rf -- "$dl_tmp"
      fail "Empty source hash: $url"
    }
    hash=$(nix hash convert --hash-algo sha256 --from nix32 --to sri "$raw")
    update_validate_hash "$hash"
    ;;
  *)
    rm -rf -- "$dl_tmp"
    fail "Unknown prefetch mode: $mode"
    ;;
  esac

  rm -rf -- "$dl_tmp"
  if ((! UPDATE_NO_CACHE)); then
    mkdir -p -- "$UPDATE_CACHE_DIR/hashes"
    local tmp_cache="$UPDATE_CACHE_DIR/hashes/.${hash_key}.$$"
    printf '%s\n' "$hash" >"$tmp_cache"
    mv -f -- "$tmp_cache" "$cache_file"
    _update_record_hash_key "$hash_key"
  fi
  printf '%s\n' "$hash"
}

# Remove temporary hash cache entries once a package update completes cleanly
update_cache_clear_used() {
  ((UPDATE_NO_CACHE)) && return 0
  local key
  for key in ${_UPDATE_USED_HASH_KEYS[@]+"${_UPDATE_USED_HASH_KEYS[@]}"}; do
    rm -f -- "$UPDATE_CACHE_DIR/hashes/$key"
  done
  _UPDATE_USED_HASH_KEYS=()
  if [[ -n ${UPDATE_TMP:-} && -f $UPDATE_TMP/used-hash-keys ]]; then
    while IFS= read -r key; do
      [[ -n $key ]] && rm -f -- "$UPDATE_CACHE_DIR/hashes/$key"
    done <"$UPDATE_TMP/used-hash-keys"
    rm -f -- "$UPDATE_TMP/used-hash-keys"
  fi
}
