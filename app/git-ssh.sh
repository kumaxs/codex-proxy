#!/bin/zsh -f
# The paired client has HTTP CONNECT, without a local SOCKS listener.
# Pass the open socket to OpenSSH so there is no additional forwarding daemon.
if [[ "${1:-}" == --github-connect ]]; then
  exec /usr/bin/python3 -I -B - "${0:A:h}/status.py" "$2" "$3" <<'PYTHON'
import os
import runpy
import socket
import sys

_, module, host, port = sys.argv
if host not in ("github.com", "ssh.github.com") or port not in ("22", "443"):
    sys.exit("Unsupported GitHub SSH endpoint")
info = runpy.run_path(module)["snapshot"]()
if (info["role"] != "client" or not info["linked"] or
        str(info["port"]) != os.environ.get("CODEX_PROXY_GIT_LINK_PORT")):
    sys.exit("GitHub SSH link is not available")
target = host + ":" + port
with socket.create_connection(("127.0.0.1", info["port"]), timeout=10) as tunnel:
    tunnel.sendall(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n".encode("ascii"))
    # A buffered reader could swallow an SSH greeting sent with the headers.
    header = bytearray()
    while not header.endswith(b"\r\n\r\n"):
        byte = tunnel.recv(1)
        if not byte or len(header) >= 8192:
            sys.exit("Invalid GitHub CONNECT response")
        header.extend(byte)
    if not header.startswith((b"HTTP/1.1 200 ", b"HTTP/1.0 200 ")):
        sys.exit("GitHub CONNECT refused")
    tunnel.settimeout(None)
    with socket.socket(fileno=1) as channel:
        socket.send_fds(channel, [b"\0"], [tunnel.fileno()])
PYTHON
fi

# Only the GitHub destinations of Git's SSH transport use these routes.
for arg in "$@"; do
  case "$arg" in
    git@github.com|github.com|git@ssh.github.com|ssh.github.com)
      if [[ -n "${CODEX_PROXY_GIT_LINK_PORT:-}" ]]; then
        exec /usr/bin/ssh -o ProxyUseFdpass=yes \
          -o 'ProxyCommand="$GIT_SSH" --github-connect %h %p' "$@"
      fi
      # macOS nc's CONNECT client rejects Upnet's HTTP/1.1 reply. Use its
      # SOCKS listener only when the same Upnet process owns both endpoints.
      owner() {
        /usr/sbin/lsof -nP -a -c '/^Upnet$/' -iTCP@127.0.0.1:"$1" -sTCP:LISTEN -t
      }
      pid="$(owner 29758)" || exit 1
      [[ "$pid" == <-> && "$(owner 29757)" == "$pid" ]] || exit 1
      exec /usr/bin/ssh -o 'ProxyCommand=/usr/bin/nc -X 5 -x 127.0.0.1:29757 %h %p' "$@"
      ;;
  esac
done
exec /usr/bin/ssh "$@"
