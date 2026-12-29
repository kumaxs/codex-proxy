#!/bin/zsh

set -u
set -o pipefail
setopt nullglob
umask 077

SCRIPT_DIR="${0:A:h}"
source "$SCRIPT_DIR/../lib/config.sh"

# Test mode is intentionally only accepted for copies under /private/tmp.
readonly SELF_PATH="${0:A}"
if [[ "${CODEX_PROXY_LAUNCHER_TEST_MODE:-0}" == "1" ]]; then
  if [[ "$SELF_PATH" != /private/tmp/* ]]; then
    print -u2 "[ERROR] test mode is refused outside /private/tmp"
    exit 64
  fi
  readonly TEST_MODE=1
  readonly TEST_PROCESS_TABLE="${CODEX_PROXY_TEST_PROCESS_TABLE:-}"
  readonly TEST_PARENT_TABLE="${CODEX_PROXY_TEST_PARENT_TABLE:-}"
  readonly TEST_SOCKET_TABLE="${CODEX_PROXY_TEST_SOCKET_TABLE:-}"
  readonly TEST_DRY_RUN="${CODEX_PROXY_TEST_DRY_RUN:-0}"
  readonly TEST_TERM_LOG="${CODEX_PROXY_TEST_TERM_LOG:-/private/tmp/codex-proxy-test-term.log}"
  readonly TEST_LOCK_OWNER_STATE="${CODEX_PROXY_TEST_LOCK_OWNER_STATE:-auto}"
  readonly LAUNCH_LOCK_DIR="${CODEX_PROXY_TEST_LOCK_DIR:-/private/tmp/com.github.kumaxs.codex-proxy-launch-test-$(/usr/bin/id -u).lock}"
else
  readonly TEST_MODE=0
  readonly TEST_PROCESS_TABLE=""
  readonly TEST_PARENT_TABLE=""
  readonly TEST_SOCKET_TABLE=""
  readonly TEST_DRY_RUN=0
  readonly TEST_TERM_LOG=""
  readonly TEST_LOCK_OWNER_STATE="live"
  readonly LAUNCH_LOCK_DIR="/private/tmp/com.github.kumaxs.codex-proxy-launch-$(/usr/bin/id -u).lock"
fi
readonly INSTALL_TRANSACTION_LOCK="/private/tmp/com.github.kumaxs.codex-proxy-install-$(/usr/bin/id -u).lock"

readonly LEGACY_PAGES_BUILD="12776"
readonly SOCKET_SAMPLE_ROUNDS=8
readonly SOCKET_SAMPLE_SLEEP_SECONDS="0.5"
readonly NO_PROXY_VALUE="localhost,127.0.0.1,::1"
typeset -a REQUIRED_ENVS=()
readonly -a FORBIDDEN_PROXY_ENVS=(
  ALL_PROXY all_proxy
  FTP_PROXY ftp_proxy
  SOCKS_PROXY socks_proxy
  WS_PROXY ws_proxy
  WSS_PROXY wss_proxy
  GIT_PROXY_COMMAND GIT_HTTP_PROXY GIT_HTTPS_PROXY
  npm_config_proxy npm_config_https_proxy
)
readonly -a CLEAR_PROXY_ENV_ARGS=(
  -u ALL_PROXY -u all_proxy
  -u NODE_OPTIONS -u NODE_USE_ENV_PROXY -u CODEX_NODE_HTTPS_PROXY
  -u FTP_PROXY -u ftp_proxy
  -u SOCKS_PROXY -u socks_proxy
  -u WS_PROXY -u ws_proxy
  -u WSS_PROXY -u wss_proxy
  -u GIT_PROXY_COMMAND -u GIT_HTTP_PROXY -u GIT_HTTPS_PROXY
  -u npm_config_proxy -u npm_config_https_proxy
)

TUNNEL_ACTION=""
WAIT_SECONDS="20"
CONFIG_PATH=""
typeset -gi LAUNCH_LOCK_HELD=0

usage() {
  cat <<'EOF_USAGE'
用法（仅用于本机 Codex Proxy 启动器）:
  launch-codex-proxied.sh [--config PATH] --preflight
  launch-codex-proxied.sh [--config PATH] --status
  launch-codex-proxied.sh [--config PATH] --list-processes
  launch-codex-proxied.sh [--config PATH] --process-state
  launch-codex-proxied.sh [--config PATH] --wait-clear [seconds]
  launch-codex-proxied.sh [--config PATH] --terminate-residuals --confirmed-by-user
  launch-codex-proxied.sh [--config PATH] --launch-and-verify
  launch-codex-proxied.sh [--config PATH] --verify-current
EOF_USAGE
}

log_info() { print -r -- "[INFO] $*"; }
log_warn() { print -u2 -r -- "[WARN] $*"; }
log_error() { print -u2 -r -- "[ERROR] $*"; }

installed_chatgpt_build() {
  local info_plist="${CHATGPT_EXECUTABLE:h:h}/Info.plist"
  /usr/bin/plutil -extract CFBundleVersion raw -o - "$info_plist" 2>/dev/null
}

parse_pid() {
  print -r -- "${1%%$'\t'*}"
}

parse_command() {
  print -r -- "${1#*$'\t'}"
}

is_bundle_command() {
  [[ "$1" == "${CHATGPT_BUNDLE_PREFIX}"* ]]
}

is_main_command() {
  [[ "$1" == "$CHATGPT_EXECUTABLE" || "$1" == "${CHATGPT_EXECUTABLE} "* ]]
}

is_app_server_command() {
  local command_line="$1"
  is_bundle_command "$command_line" && [[ " $command_line " == *" app-server "* ]]
}

is_network_service_command() {
  local command_line="$1"
  is_bundle_command "$command_line" &&
    [[ " $command_line " == *" --type=utility "* ]] &&
    [[ " $command_line " == *" --utility-sub-type=network.mojom.NetworkService "* ]]
}

parent_pid_for_pid() {
  local pid="$1"
  local parent_pid
  if (( TEST_MODE == 1 )); then
    [[ -n "$TEST_PARENT_TABLE" && -r "$TEST_PARENT_TABLE" ]] || return 1
    parent_pid="$(/usr/bin/awk -v wanted="$pid" '$1 == wanted && $2 ~ /^[0-9]+$/ { print $2; exit }' "$TEST_PARENT_TABLE")"
  else
    parent_pid="$(/bin/ps -p "$pid" -o ppid= 2>/dev/null | /usr/bin/tr -d '[:space:]')" || return 1
  fi
  [[ "$parent_pid" == <-> ]] || return 1
  print -r -- "$parent_pid"
}

all_bundle_processes() {
  local source_table
  if (( TEST_MODE == 1 )); then
    source_table="$TEST_PROCESS_TABLE"
    if [[ -z "$source_table" || ! -r "$source_table" ]]; then
      log_error "Test process snapshot is unavailable."
      return 2
    fi
    /usr/bin/awk -v prefix="$CHATGPT_BUNDLE_PREFIX" '
      $1 ~ /^[0-9]+$/ {
        pid=$1
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
        if (index($0, prefix) == 1) print pid "\t" $0
      }
    ' "$source_table"
  else
    /bin/ps -axo pid=,command= | /usr/bin/awk -v prefix="$CHATGPT_BUNDLE_PREFIX" '
      $1 ~ /^[0-9]+$/ {
        pid=$1
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
        if (index($0, prefix) == 1) print pid "\t" $0
      }
    '
  fi
}

pid_descends_from_main() {
  local pid="$1"
  local main_pid="$2"
  local current="$pid"
  local parent=""
  local depth=0
  [[ "$pid" == <-> && "$main_pid" == <-> ]] || return 1
  while (( depth < 128 )); do
    [[ "$current" == "$main_pid" ]] && return 0
    parent="$(parent_pid_for_pid "$current" 2>/dev/null)" || return 1
    [[ "$parent" != "$current" && "$parent" != "0" ]] || return 1
    current="$parent"
    (( depth += 1 ))
  done
  return 1
}

all_target_processes() {
  local snapshot record pid base_command main_pid
  local -a main_pids=()
  snapshot="$(all_bundle_processes)" || return $?

  while IFS= read -r record; do
    [[ -n "$record" ]] || continue
    pid="$(parse_pid "$record")"
    base_command="$(parse_command "$record")"
    is_main_command "$base_command" && main_pids+=("$pid")
  done <<< "$snapshot"

  (( ${#main_pids[@]} > 0 )) || return 0

  while IFS= read -r record; do
    [[ -n "$record" ]] || continue
    pid="$(parse_pid "$record")"
    for main_pid in "${main_pids[@]}"; do
      if pid_descends_from_main "$pid" "$main_pid"; then
        print -r -- "$record"
        break
      fi
    done
  done <<< "$snapshot"
}

base_command_for_pid() {
  local pid="$1"
  if (( TEST_MODE == 1 )); then
    /usr/bin/awk -v wanted="$pid" '
      $1 == wanted {
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "", $0)
        print
        exit
      }
    ' "$TEST_PROCESS_TABLE"
  else
    /bin/ps -p "$pid" -o command= 2>/dev/null
  fi
}

environment_command_for_pid() {
  local pid="$1"
  if (( TEST_MODE == 1 )); then
    base_command_for_pid "$pid"
  else
    /bin/ps eww -p "$pid" -o command= 2>/dev/null
  fi
}

process_identity_for_pid() {
  local pid="$1"
  local uid start_time executable_path

  if (( TEST_MODE == 1 )); then
    executable_path="$(base_command_for_pid "$pid")"
    executable_path="${executable_path%%[[:space:]]*}"
    [[ -n "$executable_path" ]] || return 1
    print -r -- "$(/usr/bin/id -u)\tstart-${pid}\t${executable_path}"
    return 0
  fi

  uid="$(/bin/ps -p "$pid" -o uid= 2>/dev/null | /usr/bin/tr -d '[:space:]')" || return 1
  start_time="$(/bin/ps -p "$pid" -o lstart= 2>/dev/null)" || return 1
  # Drain all records. Early exit can turn a valid large listing into SIGPIPE under pipefail.
  executable_path="$(/usr/sbin/lsof -a -p "$pid" -d txt -Fn 2>/dev/null | /usr/bin/awk '/^n/ && !seen++ { sub(/^n/, ""); print }')" || return 1
  executable_path="${executable_path:A}"
  [[ "$uid" == "$(/usr/bin/id -u)" ]] || return 1
  [[ "$executable_path" == "${CHATGPT_BUNDLE_PREFIX}"* ]] || return 1
  [[ -n "$start_time" && -n "$executable_path" ]] || return 1
  print -r -- "${uid}\t${start_time}\t${executable_path}"
}

command_has_exact_env() {
  local command_line="$1"
  local key="$2"
  local expected="$3"
  local needle="${key}=${expected}"

  /usr/bin/awk -v line="$command_line" -v needle="$needle" '
    function is_space(ch) {
      return (ch == " " || ch == "\t" || ch == "\r" || ch == "\n" || ch == "\f")
    }

    BEGIN {
      local_len = length(line)
      needle_len = length(needle)
      start = 1
      while (start <= local_len) {
        segment = substr(line, start)
        match_pos = index(segment, needle)
        if (match_pos == 0) {
          exit 1
        }
        abs_pos = start + match_pos - 1
        before_pos = abs_pos - 1
        after_pos = abs_pos + needle_len
        before = (before_pos < 1) ? " " : substr(line, before_pos, 1)
        after = (after_pos > local_len) ? " " : substr(line, after_pos, 1)
        if ((abs_pos == 1 || is_space(before)) && (after_pos > local_len || is_space(after))) {
          exit 0
        }
        start = abs_pos + needle_len
      }
      exit 1
    }
  ' >/dev/null 2>&1
}

command_has_env_key() {
  local command_line="$1"
  local key="$2"
  local needle="${key}="

  /usr/bin/awk -v line="$command_line" -v needle="$needle" '
    function is_space(ch) {
      return (ch == " " || ch == "\t" || ch == "\r" || ch == "\n" || ch == "\f")
    }

    BEGIN {
      local_len = length(line)
      needle_len = length(needle)
      start = 1
      while (start <= local_len) {
        segment = substr(line, start)
        match_pos = index(segment, needle)
        if (match_pos == 0) {
          exit 1
        }
        abs_pos = start + match_pos - 1
        before_pos = abs_pos - 1
        before = (before_pos < 1) ? " " : substr(line, before_pos, 1)
        if (abs_pos == 1 || is_space(before)) {
          exit 0
        }
        start = abs_pos + needle_len
      }
      exit 1
    }
  ' >/dev/null 2>&1
}

process_has_required_env() {
  local command_line="$1"
  local role="${2:-main}"
  local item key expected actual forbidden_key

  for item in "${REQUIRED_ENVS[@]}"; do
    key="${item%%=*}"
    expected="${item#*=}"
    if [[ "$role" == "app-server" && "$key" == "NODE_EXTRA_CA_CERTS" ]]; then
      continue
    fi
    command_has_exact_env "$command_line" "$key" "$expected" || return 1
  done
  for forbidden_key in "${FORBIDDEN_PROXY_ENVS[@]}"; do
    command_has_env_key "$command_line" "$forbidden_key" && return 1
  done
  return 0
}

has_processes() {
  local snapshot
  if ! snapshot="$(all_target_processes)"; then
    log_error "Unable to enumerate ChatGPT bundle processes; refusing to assume an empty process set."
    return 2
  fi
  [[ -n "$snapshot" ]]
}

process_state() {
  has_processes
  local rc=$?
  case "$rc" in
    0) print -r -- "present"; return 0 ;;
    1) print -r -- "absent"; return 0 ;;
    *) return "$rc" ;;
  esac
}

core_process_shape_ready() {
  local snapshot record base_command
  local main_count=0
  local app_server_count=0

  if ! snapshot="$(all_target_processes)"; then
    log_error "Unable to enumerate ChatGPT bundle processes."
    return 2
  fi

  while IFS= read -r record; do
    [[ -n "$record" ]] || continue
    base_command="$(parse_command "$record")"
    if is_main_command "$base_command"; then
      (( main_count += 1 ))
    elif is_app_server_command "$base_command"; then
      (( app_server_count += 1 ))
    fi
  done <<< "$snapshot"

  (( main_count == 1 && app_server_count >= 1 ))
}

# A bootstrap app-server can disappear before the actual local transport starts.
wait_for_core_processes() {
  local -i deadline=$(( SECONDS + 30 )) ready=0
  while (( SECONDS < deadline )); do
    if core_process_shape_ready; then
      (( ++ready >= 2 )) && return 0
    else
      ready=0
    fi
    /bin/sleep 0.25
  done
  return 1
}

list_processes() {
  local snapshot record pid base_command env_command role env_state count=0

  if ! snapshot="$(all_target_processes)"; then
    log_error "Unable to enumerate ChatGPT bundle processes."
    return 2
  fi

  while IFS= read -r record; do
    [[ -n "$record" ]] || continue
    pid="$(parse_pid "$record")"
    base_command="$(parse_command "$record")"
    env_command="$(environment_command_for_pid "$pid")"

    if is_main_command "$base_command"; then
      role="main"
    elif is_app_server_command "$base_command"; then
      role="app-server"
    else
      role="helper"
    fi

    if [[ "$role" == "helper" ]]; then
      env_state="not-checked"
    elif process_has_required_env "$env_command" "$role"; then
      env_state="env-ok"
    else
      env_state="env-bad"
    fi

    /usr/bin/printf '%s\t%s\t%s\n' "$pid" "$role" "$env_state"
    (( count += 1 ))
  done <<< "$snapshot"

  if (( count == 0 )); then
    log_info "No ChatGPT bundle process is running."
  else
    log_info "Target process count: ${count}"
  fi
}

socket_snapshot_for_pid() {
  local pid="$1"
  if (( TEST_MODE == 1 )); then
    [[ -r "$TEST_SOCKET_TABLE" ]] || return 0
    /usr/bin/awk -F $'\t' -v wanted="$pid" '$1 == wanted { print $2 }' "$TEST_SOCKET_TABLE"
  else
    /usr/sbin/lsof -a -nP -iTCP -sTCP:ESTABLISHED -p "$pid" 2>/dev/null
  fi
}

verify_process_sockets() {
  local pid="$1"
  local role="$2"
  local require_relay="$3"
  local allow_upstream="${4:-0}"
  local round line remote
  local found_relay=0
  local found_upstream=0
  local found_established=0
  local forbidden_upstream=0
  local forbidden_external_443=0
  local max_rounds="$SOCKET_SAMPLE_ROUNDS"
  (( require_relay == 0 && allow_upstream == 0 )) && max_rounds=1

  for (( round = 1; round <= max_rounds; round++ )); do
    while IFS= read -r line; do
      [[ "$line" == *"->"* ]] || continue
      remote="${line##*->}"
      remote="${remote#${remote%%[![:space:]]*}}"
      remote="${remote%%[[:space:]]*}"
      (( found_established = 1 ))

      case "$remote" in
        127.0.0.1:${RELAY_PORT}|localhost:${RELAY_PORT}|\[::1\]:${RELAY_PORT}|::1:${RELAY_PORT})
          (( found_relay = 1 ))
          ;;
        *:${UPSTREAM_PORT})
          if (( allow_upstream == 1 )); then
            (( found_upstream = 1 ))
          else
            (( forbidden_upstream = 1 ))
          fi
          ;;
        *:443)
          case "$remote" in
            127.0.0.1:443|localhost:443|\[::1\]:443|::1:443) ;;
            *) (( forbidden_external_443 = 1 )) ;;
          esac
          ;;
      esac
    done < <(socket_snapshot_for_pid "$pid")

    if (( TEST_MODE == 0 && round < max_rounds )); then
      /bin/sleep "$SOCKET_SAMPLE_SLEEP_SECONDS"
    fi
  done

  if (( forbidden_upstream == 1 )); then
    log_error "${role} PID ${pid}: direct connection to upstream port ${UPSTREAM_PORT} is forbidden."
    return 1
  fi
  if (( forbidden_external_443 == 1 )); then
    log_error "${role} PID ${pid}: direct external port 443 connection is forbidden."
    return 1
  fi
  if (( allow_upstream == 1 )); then
    if (( found_relay == 1 )); then
      log_error "${role} PID ${pid}: browser traffic unexpectedly used the loopback relay."
      return 1
    fi
    if (( found_established == 0 || found_upstream == 0 )); then
      log_error "${role} PID ${pid}: no ESTABLISHED connection to upstream port ${UPSTREAM_PORT} was observed."
      return 1
    fi
    return 0
  fi
  if (( require_relay == 1 )); then
    if (( found_established == 0 )); then
      log_error "${role} PID ${pid}: no ESTABLISHED TCP connection was observed."
      return 1
    fi
    if (( found_relay == 0 )); then
      log_error "${role} PID ${pid}: no ESTABLISHED connection to relay port ${RELAY_PORT} was observed."
      return 1
    fi
  fi
  return 0
}

# Newer builds also start CLI servers via the bundled Node utility or Spot.
# Accept only one such hop and keep the server's own env/socket checks.
valid_app_server_parent() {
  local pid="$1" main="$2" parent cmd
  parent="$(parent_pid_for_pid "$pid")" || return 1
  [[ "$parent" == "$main" ]] && return 0
  [[ "$(parent_pid_for_pid "$parent")" == "$main" ]] || return 1
  process_identity_for_pid "$parent" >/dev/null || return 1
  cmd="$(base_command_for_pid "$parent")" || return 1
  case "$cmd" in
    "${CHATGPT_BUNDLE_PREFIX}Frameworks/"*"/Helpers/"*".app/Contents/MacOS/"*)
      [[ " $cmd " == *" --type=utility "* &&
         " $cmd " == *" --utility-sub-type=node.mojom.NodeService "* ]] ;;
    "${CHATGPT_BUNDLE_PREFIX}Resources/Spot.app/Contents/MacOS/Spot" | \
    "${CHATGPT_BUNDLE_PREFIX}Resources/Spot.app/Contents/MacOS/Spot "*) return 0 ;;
    *) return 1 ;;
  esac
}

# Sampling Chromium takes several seconds. A short-lived CLI can finish
# during that window. Retry a stale snapshot once, never a policy violation.
verify_current() {
  local rc=0
  verify_snapshot || rc=$?
  (( rc == 75 )) || return "$rc"
  log_info "An app-server exited during verification. Refreshing the process list."
  rc=0
  verify_snapshot || rc=$?
  if (( rc == 75 )); then
    log_warn "The app-server list is still changing. Run verify again when startup settles."
  fi
  return "$rc"
}

app_server_exited() {
  (( TEST_MODE == 0 )) || return 1
  /bin/ps -p "$1" -o pid= >/dev/null 2>&1 && return 1
  [[ $? == 1 ]]
}

verify_snapshot() {
  local snapshot record pid base_command env_command main_identity main_command parent_pid
  local -a main_pids=()
  local -a app_server_pids=()
  local -a network_service_pids=()
  local -a node_service_pids=()
  local installed_build=""

  if ! snapshot="$(all_target_processes)"; then
    log_error "Unable to enumerate ChatGPT bundle processes."
    return 2
  fi

  while IFS= read -r record; do
    [[ -n "$record" ]] || continue
    pid="$(parse_pid "$record")"
    base_command="$(parse_command "$record")"
    if is_main_command "$base_command"; then
      main_pids+=("$pid")
    elif is_app_server_command "$base_command"; then
      app_server_pids+=("$pid")
    elif is_network_service_command "$base_command"; then
      network_service_pids+=("$pid")
    elif [[ " $base_command " == *" --utility-sub-type=node.mojom.NodeService "* ]]; then
      node_service_pids+=("$pid")
    fi
  done <<< "$snapshot"

  if (( ${#main_pids[@]} != 1 )); then
    log_error "Expected exactly one ChatGPT main process; found ${#main_pids[@]}."
    return 1
  fi
  if (( ${#app_server_pids[@]} < 1 )); then
    log_error "Expected at least one Codex app-server process; found none."
    return 1
  fi
  if (( ${#network_service_pids[@]} != 1 )); then
    log_error "Expected exactly one ChatGPT Chromium NetworkService; found ${#network_service_pids[@]}."
    return 1
  fi
  parent_pid="$(parent_pid_for_pid "${network_service_pids[1]}" 2>/dev/null)" || {
    log_error "ChatGPT Chromium NetworkService parent could not be verified."
    return 1
  }
  if [[ "$parent_pid" != "${main_pids[1]}" ]]; then
    log_error "ChatGPT Chromium NetworkService is not a direct child of the ChatGPT main process."
    return 1
  fi

  main_identity="$(process_identity_for_pid "${main_pids[1]}")" || {
    log_error "ChatGPT main process identity could not be verified from its loaded executable."
    return 1
  }
  main_command="$(base_command_for_pid "${main_pids[1]}")"
  if [[ " $main_command " != *" --proxy-server=${BROWSER_PROXY_URL} "* ]]; then
    log_error "ChatGPT is missing the Chromium proxy argument. After an update, reopen with Codex Proxy to restore account and usage access."
    return 1
  fi

  env_command="$(environment_command_for_pid "${main_pids[1]}")"
  if (( TEST_MODE == 0 )); then
    installed_build="$(installed_chatgpt_build)" || {
      log_error "Unable to read the installed ChatGPT build number."
      return 1
    }
    if ! command_has_exact_env "$env_command" "CODEX_PROXY_APP_BUILD" "$installed_build"; then
      log_error "ChatGPT build marker does not match installed build ${installed_build}; a full quit and proxied relaunch is required after an app update."
      return 1
    fi
  fi
  if [[ "$installed_build" == "$LEGACY_PAGES_BUILD" ]]; then
    command_has_exact_env "$env_command" "CODEX_APP_SERVER_FORCE_CLI" "1" || {
      log_error "Legacy Pages bridge requires the CLI transport."
      return 1
    }
  elif ! command_has_exact_env "$env_command" "NODE_USE_ENV_PROXY" "1" ||
       command_has_exact_env "$env_command" "CODEX_APP_SERVER_FORCE_CLI" "1"; then
    log_error "ChatGPT needs the proxied native durable WebSocket. Reopen it through Codex Proxy."
    return 1
  fi
  if ! process_has_required_env "$env_command" "main"; then
    log_error "ChatGPT main process environment does not exactly match the scoped proxy policy."
    return 1
  fi

  verify_process_sockets "${network_service_pids[1]}" "ChatGPT Chromium NetworkService" 0 1 || return 1

  # The durable WebSocket runs in a Node utility, outside the Rust CLI.
  for pid in "${node_service_pids[@]}"; do
    verify_process_sockets "$pid" "ChatGPT NodeService" 0 0 || return 1
  done

  for pid in "${app_server_pids[@]}"; do
    process_identity_for_pid "$pid" >/dev/null || {
      app_server_exited "$pid" && return 75
      log_error "Codex app-server PID ${pid} identity could not be verified from its loaded executable."
      return 1
    }
    env_command="$(environment_command_for_pid "$pid")"
    if ! process_has_required_env "$env_command" "app-server"; then
      app_server_exited "$pid" && return 75
      log_error "Codex app-server PID ${pid} environment does not match the scoped proxy policy."
      return 1
    fi
    verify_process_sockets "$pid" "Codex app-server" 0 0 || return 1
    valid_app_server_parent "$pid" "${main_pids[1]}" || {
      app_server_exited "$pid" && return 75
      log_error "Codex app-server PID ${pid} has an unrecognized parent under ChatGPT."
      return 1
    }
  done

  [[ "$(process_identity_for_pid "${main_pids[1]}" 2>/dev/null)" == "$main_identity" ]] || {
    log_error "ChatGPT main process identity changed during verification."
    return 1
  }
  if (( TEST_MODE == 0 )) && [[ "$installed_build" == "$LEGACY_PAGES_BUILD" ]]; then
    pages_proxy verify --pid "${main_pids[1]}" || {
      log_error "Legacy Page realtime adapter is not active for this ChatGPT process."
      return 1
    }
  fi
  log_info "Chromium, Node and CLI proxy checks passed. Page document access is a separate functional check."
  return 0
}

wait_clear() {
  local timeout_seconds="${1:-20}"
  [[ "$timeout_seconds" == <-> ]] || { log_error "wait timeout must be a non-negative integer."; return 64; }

  local ticks=$(( timeout_seconds * 4 ))
  local tick process_rc

  for (( tick = 0; tick <= ticks; tick++ )); do
    has_processes
    process_rc=$?
    case "$process_rc" in
      0) ;;
      1)
        log_info "All ChatGPT bundle processes have exited."
        return 0
        ;;
      *)
        return "$process_rc"
        ;;
    esac
    (( tick < ticks )) && /bin/sleep 0.25
  done

  log_error "Timed out while waiting for ChatGPT bundle processes to exit."
  list_processes >&2
  return 1
}

terminate_residuals() {
  if [[ "${1:-}" != "--confirmed-by-user" ]]; then
    log_error "TERM requires the explicit --confirmed-by-user acknowledgement."
    return 64
  fi

  local record pid current_identity
  local -a snapshot_records=()
  local -A snapshot_identities=()
  local snapshot_text

  if ! snapshot_text="$(all_target_processes)"; then
    log_error "Unable to enumerate ChatGPT bundle processes; TERM was not sent."
    return 2
  fi

  while IFS= read -r record; do
    [[ -n "$record" ]] || continue
    pid="$(parse_pid "$record")"
    current_identity="$(process_identity_for_pid "$pid")" || {
      log_error "PID ${pid} identity could not be verified; TERM was not sent."
      return 1
    }
    snapshot_records+=("$record")
    snapshot_identities[$pid]="$current_identity"
  done <<< "$snapshot_text"

  if (( ${#snapshot_records[@]} == 0 )); then
    log_info "No ChatGPT bundle process requires TERM."
    return 0
  fi

  log_warn "Explicitly confirmed TERM will target ${#snapshot_records[@]} ChatGPT bundle process(es)."

  for record in "${snapshot_records[@]}"; do
    pid="$(parse_pid "$record")"
    [[ "$pid" == <-> ]] || { log_warn "Skipped a non-numeric PID."; continue }

    current_identity="$(process_identity_for_pid "$pid" 2>/dev/null)"
    if [[ -z "$current_identity" || "$current_identity" != "${snapshot_identities[$pid]}" ]]; then
      log_warn "Skipped PID ${pid}; its UID/start time/loaded executable changed after snapshot."
      continue
    fi

    if (( TEST_MODE == 1 && TEST_DRY_RUN == 1 )); then
      print -r -- "kill -TERM ${pid}" >> "$TEST_TERM_LOG"
    else
      /bin/kill -TERM "$pid"
    fi
  done

  if (( TEST_MODE == 1 && TEST_DRY_RUN == 1 )); then
    return 0
  fi
  wait_clear 20
}

release_launch_lock() {
  (( LAUNCH_LOCK_HELD == 1 )) || return 0

  local owner=""
  [[ -r "$LAUNCH_LOCK_DIR/owner-pid" ]] && owner="$(<"$LAUNCH_LOCK_DIR/owner-pid")"
  if [[ -d "$LAUNCH_LOCK_DIR" && ! -L "$LAUNCH_LOCK_DIR" && "$owner" == "$$" ]]; then
    /bin/rm -f -- "$LAUNCH_LOCK_DIR/owner-pid"
    /bin/rmdir -- "$LAUNCH_LOCK_DIR" 2>/dev/null || true
  fi
  LAUNCH_LOCK_HELD=0
}

acquire_launch_lock() {
  local owner="" lock_uid="" owner_uid="" ps_rc

  if [[ -e "$INSTALL_TRANSACTION_LOCK" || -L "$INSTALL_TRANSACTION_LOCK" ]]; then
    log_error "A Codex Proxy install transaction is active or incomplete; refusing launch."
    return 1
  fi

  if ! /bin/mkdir "$LAUNCH_LOCK_DIR" 2>/dev/null; then
    if [[ ! -d "$LAUNCH_LOCK_DIR" || -L "$LAUNCH_LOCK_DIR" ]]; then
      log_error "Launch lock path is not a real directory; refusing concurrent launch."
      return 1
    fi

    lock_uid="$(/usr/bin/stat -f '%u' "$LAUNCH_LOCK_DIR" 2>/dev/null)" || return 1
    if [[ "$lock_uid" != "$(/usr/bin/id -u)" ]]; then
      log_error "Launch lock is not owned by the current user."
      return 1
    fi
    if [[ ! -r "$LAUNCH_LOCK_DIR/owner-pid" ]]; then
      log_error "Launch lock exists without a readable owner; refusing concurrent launch."
      return 1
    fi
    owner="$(<"$LAUNCH_LOCK_DIR/owner-pid")"
    if [[ "$owner" != <-> ]]; then
      log_error "Launch lock has an invalid owner; refusing concurrent launch."
      return 1
    fi

    if (( TEST_MODE == 1 )); then
      case "$TEST_LOCK_OWNER_STATE" in
        active)
          owner_uid="$(/usr/bin/id -u)"
          ps_rc=0
          ;;
        stale)
          owner_uid=""
          ps_rc=1
          ;;
        foreign)
          owner_uid="0"
          ps_rc=0
          ;;
        error)
          owner_uid=""
          ps_rc=2
          ;;
        *)
          owner_uid="$(/bin/ps -p "$owner" -o uid= 2>/dev/null | /usr/bin/tr -d '[:space:]')"
          ps_rc=$?
          ;;
      esac
    else
      owner_uid="$(/bin/ps -p "$owner" -o uid= 2>/dev/null | /usr/bin/tr -d '[:space:]')"
      ps_rc=$?
    fi

    case "$ps_rc" in
      0)
        if [[ -z "$owner_uid" ]]; then
          log_error "Launch lock owner lookup returned no UID; refusing concurrent launch."
        elif [[ "$owner_uid" != "$(/usr/bin/id -u)" ]]; then
          log_error "Launch lock refers to another user process; refusing concurrent launch."
        else
          log_error "Another Codex Proxy launch is already active (PID ${owner})."
        fi
        return 1
        ;;
      1)
        ;;
      *)
        log_error "Launch lock owner lookup failed (ps rc=${ps_rc}); refusing concurrent launch."
        return 1
        ;;
    esac

    /bin/rm -f -- "$LAUNCH_LOCK_DIR/owner-pid"
    /bin/rmdir -- "$LAUNCH_LOCK_DIR" 2>/dev/null || {
      log_error "Stale launch lock could not be removed safely."
      return 1
    }
    /bin/mkdir "$LAUNCH_LOCK_DIR" 2>/dev/null || {
      log_error "Launch lock could not be re-created after stale-lock cleanup."
      return 1
    }
  fi

  /bin/chmod 700 "$LAUNCH_LOCK_DIR" || {
    /bin/rmdir -- "$LAUNCH_LOCK_DIR" 2>/dev/null || true
    log_error "Launch lock permissions could not be secured."
    return 1
  }

  if ! /usr/bin/printf '%s\n' "$$" > "$LAUNCH_LOCK_DIR/owner-pid"; then
    /bin/rm -f -- "$LAUNCH_LOCK_DIR/owner-pid"
    /bin/rmdir -- "$LAUNCH_LOCK_DIR" 2>/dev/null || true
    log_error "Launch lock owner could not be recorded."
    return 1
  fi

  LAUNCH_LOCK_HELD=1
  trap 'release_launch_lock' EXIT
  trap 'release_launch_lock; exit 129' HUP
  trap 'release_launch_lock; exit 130' INT
  trap 'release_launch_lock; exit 143' TERM
}

pages_proxy() {
  "${CODEX_PROXY_MITMDUMP_PATH:h}/python3" "${SCRIPT_DIR}/pages-realtime-proxy.py" --mode "$1" \
    --app "$CHATGPT_EXECUTABLE" --proxy "$BROWSER_PROXY_URL" \
    --state "${CODEX_PROXY_RUNTIME_HOME}/pages-status.json" "${@:2}"
}

# Wait for this launch only. The updater may replace the bundle and start a
# fresh, unproxied process through LaunchServices after the old main exits.
unproxied_update_pid() {
  local old_build="$1" build snapshot record cmd pid=""
  build="$(installed_chatgpt_build)" || return 1
  [[ -n "$build" && "$build" != "$old_build" ]] || return 1
  snapshot="$(all_bundle_processes)" || return 1
  while IFS= read -r record; do
    [[ -n "$record" ]] || continue
    cmd="$(parse_command "$record")"
    is_main_command "$cmd" || continue
    [[ -z "$pid" && " $cmd " != *" --proxy-server"* ]] || return 1
    pid="$(parse_pid "$record")"
  done <<< "$snapshot"
  [[ "$pid" == <-> ]] || return 1
  process_identity_for_pid "$pid" >/dev/null || return 1
  print -r -- "$pid"
}

offer_update_recovery() {
  local old_build="$1" delay pid identity choice
  for delay in 2 4 8 16 30; do
    /bin/sleep "$delay"
    pid="$(unproxied_update_pid "$old_build")" || continue
    identity="$(process_identity_for_pid "$pid")" || return 0
    log_warn "ChatGPT restarted after an update without its proxy. Offering recovery."
    choice="$(/usr/bin/osascript -e 'button returned of (display dialog "ChatGPT 更新后没有使用代理，账户和用量可能无法加载。保存好工作后，可通过 Codex Proxy 重新打开。" with title "Codex Proxy" buttons {"稍后", "通过代理重启"} default button "稍后" cancel button "稍后" giving up after 600)' 2>/dev/null)" || return 0
    [[ "$choice" == "通过代理重启" ]] || return 0
    # Never quit a replacement session or fall back to a direct launch.
    if preflight && [[ "$(unproxied_update_pid "$old_build")" == "$pid" ]] &&
       [[ "$(process_identity_for_pid "$pid")" == "$identity" ]] &&
       quit_updated_app "$pid" && wait_clear 25 &&
       /bin/zsh "$SELF_PATH" --config "$CONFIG_PATH" --launch-and-verify; then
      return 0
    fi
    /usr/bin/osascript -e 'display notification "恢复未完成，请检查当前会话并打开 Codex Proxy。" with title "Codex Proxy"' || true
    return 0
  done
}

quit_updated_app() {
  /usr/bin/osascript -l JavaScript - "$1" "$CHATGPT_EXECUTABLE" <<'JXA'
ObjC.import('AppKit')
function run(argv) {
  const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(argv[0]))
  if (!app || ObjC.unwrap(app.bundleIdentifier) !== 'com.openai.codex' ||
      ObjC.unwrap(app.executableURL.path) !== argv[1] || !app.terminate) {
    throw new Error('Cannot request a graceful quit for this ChatGPT instance')
  }
}
JXA
}

launch_chatgpt() {
  local installed_build
  installed_build="$(installed_chatgpt_build)" || {
    log_error "Unable to read the installed ChatGPT build number."
    return 1
  }
  local -a app_env=(
    HTTP_PROXY="$RELAY_URL"
    HTTPS_PROXY="$RELAY_URL"
    http_proxy="$RELAY_URL"
    https_proxy="$RELAY_URL"
    CODEX_CA_CERTIFICATE="$RELAY_CA"
    SSL_CERT_FILE="$RELAY_CA"
    NODE_EXTRA_CA_CERTS="$RELAY_CA"
    CODEX_PROXY_APP_BUILD="$installed_build"
    NO_PROXY="$NO_PROXY_VALUE"
    no_proxy="$NO_PROXY_VALUE"
  )
  # Forcing a second CLI here would compete for the local enrollment.
  # These two clients do not inherit the HTTP transport automatically.
  local helpers="${SCRIPT_DIR:h}"
  if [[ "$installed_build" != "$LEGACY_PAGES_BUILD" ]]; then
    if [[ -x "$helpers/node-repl.sh" &&
          -x "${CHATGPT_EXECUTABLE:h:h}/Resources/cua_node/bin/node_repl" &&
          "$CONFIG_PATH" == "$CODEX_PROXY_DEFAULT_HOME/config/$CODEX_PROXY_CONFIG_FILENAME" ]]; then
      app_env+=(CODEX_NODE_REPL_PATH="$helpers/node-repl.sh")
    fi
    if [[ -x "$helpers/git-ssh.sh" ]]; then
      local route="$CODEX_PROXY_RUNTIME_HOME/config/route.json" link_port
      if [[ -f "$route" && ! -L "$route" &&
            "$(/usr/bin/plutil -extract role raw -o - "$route" 2>/dev/null)" == client ]]; then
        link_port="$(/usr/bin/plutil -extract linkPort raw -o - "$route" 2>/dev/null)"
        if [[ "$link_port" == <-> && "$BROWSER_PROXY_URL" == "http://127.0.0.1:$link_port" ]]; then
          app_env+=(GIT_SSH="$helpers/git-ssh.sh" CODEX_PROXY_GIT_LINK_PORT="$link_port")
        fi
      elif [[ "$BROWSER_PROXY_URL" == http://127.0.0.1:29758 ]]; then
        app_env+=(GIT_SSH="$helpers/git-ssh.sh")
      fi
    fi
  fi
  (
    trap - EXIT INT TERM
    trap '' HUP
    if [[ "$installed_build" == "$LEGACY_PAGES_BUILD" ]]; then
      # Build 12776 requires the companion's inherited private pipe.
      app_env+=(CODEX_APP_SERVER_FORCE_CLI=1)
      /usr/bin/nohup /usr/bin/env "${CLEAR_PROXY_ENV_ARGS[@]}" "${app_env[@]}" \
        "${CODEX_PROXY_MITMDUMP_PATH:h}/python3" "${SCRIPT_DIR}/pages-realtime-proxy.py" --mode launch \
        --app "$CHATGPT_EXECUTABLE" --proxy "$BROWSER_PROXY_URL" \
        --state "${CODEX_PROXY_RUNTIME_HOME}/pages-status.json" -- "--proxy-server=$BROWSER_PROXY_URL"
    elif codex_proxy_open_app "$CHATGPT_EXECUTABLE" wait "--proxy-server=$BROWSER_PROXY_URL" \
        "${app_env[@]}" NODE_USE_ENV_PROXY=1; then
      if [[ "${TEST_MODE:-1}" == 0 ]]; then
        offer_update_recovery "$installed_build"
      fi
    else
      log_error "Launch Services could not open ChatGPT or wait for it to exit."
      return 1
    fi
  ) >> "$LAUNCHER_LOG" 2>&1 </dev/null &
}

preflight() {
  local failed=0
  local full_diagnostics="${1:-false}"
  log_info "Checking proxy launch requirements."

  if [[ -e "$INSTALL_TRANSACTION_LOCK" || -L "$INSTALL_TRANSACTION_LOCK" ]]; then
    log_error "A Codex Proxy install transaction is active or incomplete; refusing preflight."
    return 1
  fi

  [[ -x "$CHATGPT_EXECUTABLE" ]] || { log_error "ChatGPT executable is missing."; failed=1; }
  [[ -x "$START_RELAY" ]] || { log_error "start-relay.sh is missing or not executable."; failed=1; }
  [[ -x "$PROXY_HEALTH" ]] || { log_error "proxy-health.sh is missing or not executable."; failed=1; }
  [[ -x /usr/bin/nc ]] || { log_error "nc is unavailable."; failed=1; }
  [[ -x /usr/sbin/lsof ]] || { log_error "lsof is unavailable."; failed=1; }

  if (( failed != 0 )); then
    return 1
  fi

  if ! /usr/bin/nc -z -G 3 "$UPSTREAM_HOST" "$UPSTREAM_PORT" >/dev/null 2>&1; then
    log_error "Upstream HTTP proxy is not listening on ${UPSTREAM_HOST}:${UPSTREAM_PORT}."
    return 1
  fi

  /usr/bin/env "${CLEAR_PROXY_ENV_ARGS[@]}" /bin/zsh "$START_RELAY" --config "$CONFIG_PATH" >/dev/null || {
    log_error "Relay ownership/health validation failed; it was not replaced automatically."
    return 1
  }

  [[ -r "$RELAY_CA" ]] || { log_error "Relay CA is missing or unreadable."; failed=1; }
  if (( failed != 0 )); then
    return 1
  fi

  # Slow, version-sensitive HTTPS/WebSocket probes are opt-in diagnostics,
  # never a prerequisite for starting the configured proxy path.
  if [[ "$full_diagnostics" == "true" ]]; then
    /bin/zsh "$PROXY_HEALTH" --config "$CONFIG_PATH" --full || {
      log_warn "Optional HTTPS/WebSocket diagnostics failed. ChatGPT launch is still available; check proxy configuration or update Codex Proxy if features fail."
      return 1
    }
  fi

  if (( TEST_MODE == 0 )); then
    local installed_build
    installed_build="$(installed_chatgpt_build)" || return 1
    if [[ "$installed_build" == "$LEGACY_PAGES_BUILD" ]]; then
      pages_proxy check || log_warn "Legacy Pages companion check failed; check runtime dependencies if Pages fail."
    fi
  fi
  log_info "Proxy launch requirements passed."
  return 0
}

status() {
  local rc=0
  local process_rc

  if /usr/bin/nc -z -G 3 "$UPSTREAM_HOST" "$UPSTREAM_PORT" >/dev/null 2>&1; then
    log_info "Upstream ${UPSTREAM_HOST}:${UPSTREAM_PORT} is listening."
  else
    log_error "Upstream ${UPSTREAM_HOST}:${UPSTREAM_PORT} is unavailable."
    rc=1
  fi

  if /usr/bin/nc -z -G 3 "$RELAY_BIND_HOST" "$RELAY_PORT" >/dev/null 2>&1; then
    log_info "Relay ${RELAY_BIND_HOST}:${RELAY_PORT} is listening."
  else
    log_error "Relay ${RELAY_BIND_HOST}:${RELAY_PORT} is unavailable."
    rc=1
  fi

  list_processes
  process_rc=$?
  (( process_rc == 0 )) || return "$process_rc"

  has_processes
  process_rc=$?
  case "$process_rc" in
    0) verify_current || rc=1 ;;
    1) ;;
    *) return "$process_rc" ;;
  esac

  return "$rc"
}

init_runtime() {
  CODEX_PROXY_HOME="${CODEX_PROXY_HOME:-$CODEX_PROXY_DEFAULT_HOME}"
  if [[ -z "$CONFIG_PATH" ]]; then
    codex_proxy_init_runtime_paths
    CONFIG_PATH="$CODEX_PROXY_CONFIG_PATH"
  fi
  if ! codex_proxy_load_config "$CONFIG_PATH"; then
    return 1
  fi

  CHATGPT_EXECUTABLE="$CODEX_PROXY_CHATGPT_APP_PATH"
  CHATGPT_BUNDLE_PREFIX="${CODEX_PROXY_CHATGPT_APP_PATH:h:h}/"
  RELAY_URL="$CODEX_PROXY_RELAY_URL"
  RELAY_CA="$(codex_proxy_effective_ca)" || return 1
  RELAY_PORT="${CODEX_PROXY_LISTEN_PORT}"
  RELAY_BIND_HOST="${CODEX_PROXY_LISTEN_HOST_FOR_BIND}"
  UPSTREAM_HOST="$CODEX_PROXY_UPSTREAM_HOST"
  UPSTREAM_PORT="$CODEX_PROXY_UPSTREAM_PORT"
  BROWSER_PROXY_URL="$CODEX_PROXY_UPSTREAM_PROXY_URL"
  START_RELAY="$CODEX_PROXY_BIN_DIR/start-relay.sh"
  PROXY_HEALTH="$CODEX_PROXY_BIN_DIR/proxy-health.sh"
  ROTATE_LOG="$CODEX_PROXY_BIN_DIR/rotate-launcher-log.sh"
  LAUNCHER_LOG="$CODEX_PROXY_RUNTIME_HOME/launcher.log"

  REQUIRED_ENVS=(
    "HTTP_PROXY=${RELAY_URL}"
    "HTTPS_PROXY=${RELAY_URL}"
    "http_proxy=${RELAY_URL}"
    "https_proxy=${RELAY_URL}"
    "CODEX_CA_CERTIFICATE=${RELAY_CA}"
    "SSL_CERT_FILE=${RELAY_CA}"
    "NODE_EXTRA_CA_CERTS=${RELAY_CA}"
    "NO_PROXY=${NO_PROXY_VALUE}"
    "no_proxy=${NO_PROXY_VALUE}"
  )
  return 0
}

launch_and_verify() {
  local process_rc

  acquire_launch_lock || return 1
  has_processes
  process_rc=$?
  case "$process_rc" in
    0)
      log_error "Refusing to launch while any ChatGPT bundle process remains."
      list_processes >&2
      return 1
      ;;
    1) ;;
    *)
      return "$process_rc"
      ;;
  esac

  preflight || return 1

  has_processes
  process_rc=$?
  case "$process_rc" in
    0)
      log_error "A ChatGPT bundle process appeared during preflight; refusing a raced second launch."
      list_processes >&2
      return 1
      ;;
    1) ;;
    *)
      return "$process_rc"
      ;;
  esac

  if [[ ! -x "$ROTATE_LOG" ]]; then
    log_error "Launcher log rotation helper is missing or not executable."
    return 1
  fi
  if ! /bin/zsh "$ROTATE_LOG"; then
    log_error "Launcher log path is unsafe or rotation failed; launch was refused."
    return 1
  fi

  launch_chatgpt || { log_error "The proxied ChatGPT process could not be started."; return 1; }

  if ! wait_for_core_processes; then
    log_error "A unique ChatGPT main process and Codex app-server did not appear within 30 seconds."
    log_error "The launched app may still be running in an unverified state; close it manually before retrying. No automatic TERM was sent."
    return 1
  fi

  if verify_current; then
    return 0
  fi

  /bin/sleep 3
  verify_current || {
    log_warn "ChatGPT was launched with the configured proxy, but postflight verification is inconclusive. No direct-launch fallback was used. If connectivity fails, run verify or update Codex Proxy."
    return 0
  }
}

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      --config)
        if (( $# < 2 )); then
          usage
          return 64
        fi
        CONFIG_PATH="$2"
        if [[ "$CONFIG_PATH" != /* ]]; then
          log_error "--config requires an absolute path."
          return 64
        fi
        shift 2
        ;;
      --preflight)
        [[ -z "$TUNNEL_ACTION" ]] || { log_error "Only one action can be used at once."; usage; return 64; }
        TUNNEL_ACTION="preflight"
        shift
        ;;
      --status)
        [[ -z "$TUNNEL_ACTION" ]] || { log_error "Only one action can be used at once."; usage; return 64; }
        TUNNEL_ACTION="status"
        shift
        ;;
      --list-processes)
        [[ -z "$TUNNEL_ACTION" ]] || { log_error "Only one action can be used at once."; usage; return 64; }
        TUNNEL_ACTION="list-processes"
        shift
        ;;
      --process-state)
        [[ -z "$TUNNEL_ACTION" ]] || { log_error "Only one action can be used at once."; usage; return 64; }
        TUNNEL_ACTION="process-state"
        shift
        ;;
      --wait-clear)
        [[ -z "$TUNNEL_ACTION" ]] || { log_error "Only one action can be used at once."; usage; return 64; }
        TUNNEL_ACTION="wait-clear"
        if (( $# >= 2 )) && [[ "$2" == <-> ]]; then
          WAIT_SECONDS="$2"
          shift 2
        elif (( $# >= 2 )) && [[ "$2" != --* ]]; then
          log_error "Invalid --wait-clear timeout: $2"
          usage
          return 64
        else
          WAIT_SECONDS="20"
          shift
        fi
        ;;
      --terminate-residuals)
        [[ -z "$TUNNEL_ACTION" ]] || { log_error "Only one action can be used at once."; usage; return 64; }
        TUNNEL_ACTION="terminate-residuals"
        if [[ "${2:-}" != "--confirmed-by-user" ]]; then
          log_error "The --terminate-residuals action requires --confirmed-by-user."
          usage
          return 64
        fi
        shift 2
        ;;
      --launch-and-verify)
        [[ -z "$TUNNEL_ACTION" ]] || { log_error "Only one action can be used at once."; usage; return 64; }
        TUNNEL_ACTION="launch-and-verify"
        shift
        ;;
      --verify-current)
        [[ -z "$TUNNEL_ACTION" ]] || { log_error "Only one action can be used at once."; usage; return 64; }
        TUNNEL_ACTION="verify-current"
        shift
        ;;
      --confirmed-by-user)
        [[ "$TUNNEL_ACTION" == "terminate-residuals" ]] || {
          log_error "Unexpected --confirmed-by-user without --terminate-residuals."
          return 64
        }
        shift
        ;;
      -h|--help|help)
        usage
        exit 0
        ;;
      --)
        shift
        break
        ;;
      --*)
        log_error "Unknown option: $1"
        usage
        return 64
        ;;
      *)
        log_error "Unknown argument: $1"
        usage
        return 64
        ;;
    esac
  done

  if (( $# > 0 )); then
    log_error "Unexpected trailing argument: $1"
    usage
    return 64
  fi

  if [[ -z "$TUNNEL_ACTION" ]]; then
    usage
    return 64
  fi

  return 0
}

main() {
  parse_args "$@" || return $?

  if [[ -z "$CONFIG_PATH" ]]; then
    CONFIG_PATH=""
  fi
  if ! init_runtime; then
    return 1
  fi

  case "$TUNNEL_ACTION" in
    preflight) preflight true ;;
    status) status ;;
    list-processes) list_processes ;;
    process-state) process_state ;;
    wait-clear) wait_clear "$WAIT_SECONDS" ;;
    terminate-residuals) terminate_residuals --confirmed-by-user ;;
    launch-and-verify) launch_and_verify ;;
    verify-current) verify_current ;;
    *)
      usage
      return 64
      ;;
  esac
}

main "$@"
