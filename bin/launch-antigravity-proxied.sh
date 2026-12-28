#!/bin/zsh

# Launch the installed Antigravity Electron app through the existing Codex Proxy.
# Browser/Chromium traffic uses the configured upstream directly; background
# HTTP(S) clients use the relay or a full-passthrough link. This does not modify the app
# bundle, macOS system proxy, or system trust store.

set -u
set -o pipefail
umask 077

readonly SCRIPT_DIR="${0:A:h}"
source "${SCRIPT_DIR}/../lib/config.sh"

usage() {
  cat <<'EOF_USAGE'
Usage: launch-antigravity-proxied.sh [--config PATH] [--status]
  Default action launches Antigravity with browser and background traffic proxied.
  --config PATH  Use the existing Codex Proxy config file.
  --status       Check configured proxy listeners and Antigravity process state.
EOF_USAGE
}

log_info() { print -r -- "[INFO] $*"; }
log_error() { print -u2 -r -- "[ERROR] $*"; }

CONFIG_PATH=""
ACTION="launch"

while (( $# > 0 )); do
  case "$1" in
    --config)
      (( $# >= 2 )) && [[ -n "$2" && "$2" != --* ]] || { log_error "--config requires a path."; exit 64; }
      CONFIG_PATH="$2"
      shift 2
      ;;
    --status)
      [[ "$ACTION" == "launch" ]] || { log_error "Only one action may be selected."; exit 64; }
      ACTION="status"
      shift
      ;;
    -h|--help|help)
      usage
      exit 0
      ;;
    *)
      log_error "Unknown argument: $1"
      usage
      exit 64
      ;;
  esac
done

if [[ -z "$CONFIG_PATH" ]]; then
  codex_proxy_init_runtime_paths
  CONFIG_PATH="$CODEX_PROXY_CONFIG_PATH"
fi
codex_proxy_load_config "$CONFIG_PATH" || exit 1

readonly APP_PATH="/Applications/Antigravity.app"
readonly APP_EXECUTABLE="${APP_PATH}/Contents/MacOS/Antigravity"
readonly UPSTREAM_URL="$CODEX_PROXY_UPSTREAM_PROXY_URL"
# A managed client link already forwards TLS unchanged. Avoid an extra
# loopback hop only for this route, preserving all other relay policies.
readonly PROFILE="$CODEX_PROXY_RUNTIME_HOME/config/route.json"
if [[ -f "$PROFILE" && ! -L "$PROFILE" && "$CODEX_PROXY_PASSTHROUGH_REGEX" == '.*:443$' &&
      "$(/usr/bin/plutil -extract role raw -o - "$PROFILE" 2>/dev/null)" == client &&
      "$UPSTREAM_URL" == "http://127.0.0.1:$(/usr/bin/plutil -extract linkPort raw -o - "$PROFILE" 2>/dev/null)" ]]; then
  readonly RELAY_URL="$UPSTREAM_URL"
else
  readonly RELAY_URL="$CODEX_PROXY_RELAY_URL"
fi
readonly UPSTREAM_HOST="$CODEX_PROXY_UPSTREAM_HOST"
readonly UPSTREAM_PORT="$CODEX_PROXY_UPSTREAM_PORT"
readonly RELAY_HOST="$CODEX_PROXY_LISTEN_HOST_FOR_BIND"
readonly RELAY_PORT="$CODEX_PROXY_LISTEN_PORT"
readonly NO_PROXY_VALUE="localhost,127.0.0.1,::1"
RELAY_CA=""

main_pid() {
  /usr/bin/pgrep -f '^/Applications/Antigravity[.]app/Contents/MacOS/Antigravity([[:space:]]|$)' | /usr/bin/head -n 1
}

proxy_env_matches() {
  local fields=" $1 " key
  for key in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
    [[ "$fields" == *" ${key}=${RELAY_URL} "* ]] || return 1
  done
  [[ "$fields" == *" NODE_USE_ENV_PROXY=1 "* &&
     "$fields" == *" NO_PROXY=${NO_PROXY_VALUE} "* &&
     "$fields" == *" no_proxy=${NO_PROXY_VALUE} "* &&
     "$fields" != *" ALL_PROXY="* && "$fields" != *" all_proxy="* ]]
}

verify_running() {
  local pid="$1" server_pid command_line
  command_line="$(/bin/ps -p "$pid" -o command= 2>/dev/null)"
  if [[ " $command_line " != *" --proxy-server=${UPSTREAM_URL} "* ]] ||
     ! proxy_env_matches "$(/bin/ps eww -p "$pid" -o command= 2>/dev/null)"; then
    log_error "Antigravity PID $pid lacks the expected proxy settings. Quit and reopen from the Codex Proxy menu."
    return 1
  fi
  server_pid="$(/usr/bin/pgrep -P "$pid" -f '^/Applications/Antigravity[.]app/Contents/Resources/bin/language_server([[:space:]]|$)' | /usr/bin/head -n 1)"
  if [[ -z "$server_pid" ]]; then
    log_error "Antigravity language_server is not running yet. Check --status after startup."
    return 1
  fi
  if ! proxy_env_matches "$(/bin/ps eww -p "$server_pid" -o command= 2>/dev/null)"; then
    log_error "Antigravity language_server PID $server_pid lacks the expected relay settings. Check login shell proxy exports and relaunch."
    return 1
  fi
  log_info "Antigravity PID $pid has the Chromium proxy argument. Both it and language_server PID $server_pid have the expected relay environment."
}

check_listeners() {
  if ! /usr/bin/nc -z "$UPSTREAM_HOST" "$UPSTREAM_PORT" >/dev/null 2>&1; then
    log_error "Upstream proxy ${UPSTREAM_HOST}:${UPSTREAM_PORT} is not listening. Start the existing upstream proxy first."
    return 1
  fi
  if [[ "$RELAY_URL" != "$UPSTREAM_URL" ]] && ! /usr/bin/nc -z "$RELAY_HOST" "$RELAY_PORT" >/dev/null 2>&1; then
    log_error "Codex Proxy relay ${RELAY_HOST}:${RELAY_PORT} is not listening. Start it with the existing start-relay.sh first."
    return 1
  fi
  return 0
}

case "$ACTION" in
  status)
    check_listeners || exit 1
    log_info "Upstream ${UPSTREAM_HOST}:${UPSTREAM_PORT} is listening."
    log_info "Background route $RELAY_URL is listening."
    if MAIN_PID="$(main_pid)"; then
      verify_running "$MAIN_PID" || exit 1
    else
      log_info "Antigravity is not running."
    fi
    exit 0
    ;;
  launch) ;;
esac

[[ -x "$APP_EXECUTABLE" ]] || { log_error "Antigravity executable not found at ${APP_EXECUTABLE}."; exit 1; }
if MAIN_PID="$(main_pid)"; then
  log_error "Antigravity is already running. Quit it completely, then relaunch using this script; reusing an existing Electron process cannot reliably apply proxy settings."
  exit 1
fi
check_listeners || exit 1
RELAY_CA="$(codex_proxy_effective_ca)" || { log_error "Could not resolve the appropriate TLS trust bundle."; exit 1; }
[[ -r "$RELAY_CA" ]] || { log_error "TLS trust bundle is not readable: ${RELAY_CA}"; exit 1; }

# The Hub merges an interactive login shell's environment into language_server.
# Mark managed launches so shell startup files can preserve the relay settings.
APP_BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$APP_PATH/Contents/Info.plist")" ||
  { log_error "Could not read the Antigravity build."; exit 1; }

# No proxy fallback: if the required existing local services are unavailable,
# refuse to launch rather than silently starting an unproxied application.
log_info "Launching Antigravity ${APP_PATH} with Chromium upstream ${UPSTREAM_URL} and background relay ${RELAY_URL}."
/usr/bin/nohup /usr/bin/env \
  -u ALL_PROXY -u all_proxy \
  -u FTP_PROXY -u ftp_proxy \
  -u SOCKS_PROXY -u socks_proxy \
  -u WS_PROXY -u ws_proxy -u WSS_PROXY -u wss_proxy \
  -u NODE_OPTIONS -u NODE_USE_ENV_PROXY -u CODEX_NODE_HTTPS_PROXY \
  -u GIT_PROXY_COMMAND -u GIT_HTTP_PROXY -u GIT_HTTPS_PROXY \
  -u npm_config_proxy -u npm_config_https_proxy \
  CODEX_PROXY_APP_BUILD="$APP_BUILD" \
  HTTP_PROXY="$RELAY_URL" \
  HTTPS_PROXY="$RELAY_URL" \
  http_proxy="$RELAY_URL" \
  https_proxy="$RELAY_URL" \
  NODE_USE_ENV_PROXY=1 \
  NODE_EXTRA_CA_CERTS="$RELAY_CA" \
  SSL_CERT_FILE="$RELAY_CA" \
  CODEX_CA_CERTIFICATE="$RELAY_CA" \
  NO_PROXY="$NO_PROXY_VALUE" \
  no_proxy="$NO_PROXY_VALUE" \
  "$APP_EXECUTABLE" "--proxy-server=$UPSTREAM_URL" >> "${CODEX_PROXY_RUNTIME_HOME}/antigravity-launcher.log" 2>&1 </dev/null &

for attempt in {1..15}; do
  if MAIN_PID="$(main_pid)" && /usr/bin/pgrep -P "$MAIN_PID" -f '^/Applications/Antigravity[.]app/Contents/Resources/bin/language_server([[:space:]]|$)' >/dev/null; then
    break
  fi
  sleep 0.5
done
if ! MAIN_PID="$(main_pid)"; then
  log_error "Antigravity did not remain running after launch. Check ${CODEX_PROXY_RUNTIME_HOME}/antigravity-launcher.log."
  exit 1
fi

verify_running "$MAIN_PID" || exit 1
log_info "Background proxy sockets must be confirmed during real Agent requests; status does not guarantee every component honors the proxy."
exit 0
