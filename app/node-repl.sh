#!/bin/zsh -f
# The desktop app rebuilds its MCP environment with a narrow allowlist.
# Read the same validated menu profile and keep the original binary and argv.
unset CODEX_PROXY_HOME
source "${0:A:h}/lib/config.sh" || exit 1
codex_proxy_init_runtime_paths
codex_proxy_load_config "$CODEX_PROXY_CONFIG_PATH" || exit 1
target="${CODEX_PROXY_CHATGPT_APP_PATH:h:h}/Resources/cua_node/bin/node_repl"
[[ -x "$target" ]] || exit 1
export HTTP_PROXY="$CODEX_PROXY_RELAY_URL" HTTPS_PROXY="$CODEX_PROXY_RELAY_URL"
export http_proxy="$HTTP_PROXY" https_proxy="$HTTPS_PROXY" NODE_USE_ENV_PROXY=1
export NO_PROXY="127.0.0.1,localhost,::1" no_proxy="127.0.0.1,localhost,::1"
exec "$target" "$@"
