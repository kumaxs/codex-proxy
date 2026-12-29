#!/bin/zsh -f
# Git invokes this only under the local Upnet profile. Leave other hosts alone.
for arg in "$@"; do
  case "$arg" in
    git@github.com|github.com|git@ssh.github.com|ssh.github.com)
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
