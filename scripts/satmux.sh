#!/usr/bin/env bash
# satmux inflight relay: this Mac <-> `ssh server` (home.jackhogan.me:8445), TLS 1.3 PSK carriers.
# Key lives in 1Password (Personal/satmux-psk) and server:~/.config/satmux/psk (0400).
# Code: auto-managed in ~/.local/share/satmux (override with SATMUX_REPO), main of github.com/ImTheSquid/satmux (fork of Th0rgal/satmux).
#   setup   deploy fork main + systemd unit + key to the server (creates the key if 1Password has none)
#   rotate  new key -> 1Password + server
#   on      start client, then route macOS/git/gh through it
#   off     restore direct routing, stop client
#   status  client, carriers, proxy, server state
set -euo pipefail

REPO="${SATMUX_REPO:-${XDG_DATA_HOME:-$HOME/.local/share}/satmux}"
FORK=https://github.com/ImTheSquid/satmux.git
HOST=home.jackhogan.me
PORT=8445
CARRIERS=12
OP_VAULT=Personal
OP_ITEM=satmux-psk
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/satmux"
PIDF="$STATE/client.pid"
LOG="$STATE/client.log"

die() { echo "satmux: $*" >&2; exit 1; }
running() { [ -f "$PIDF" ] && ps -o pid= -p "$(cat "$PIDF")" >/dev/null 2>&1; }

ensure_repo() {
  if [ -f "$REPO/satmux.py" ] && [ -x "$REPO/bin/satmux-macos" ]; then
    return 0
  fi
  if [ ! -d "$REPO/.git" ]; then
    mkdir -p "$(dirname "$REPO")"
    git clone -q "$FORK" "$REPO" \
      || die "failed to clone $FORK into $REPO (run '$0 setup' while online)"
  fi
  [ -f "$REPO/satmux.py" ] && [ -x "$REPO/bin/satmux-macos" ] \
    || die "$REPO is missing satmux.py or bin/satmux-macos"
}

sync_repo() {
  # Client and server must run the same commit: deploy only what is pushed.
  if [ -n "${SATMUX_REPO:-}" ]; then
    [ -d "$REPO/.git" ] || die "$REPO is not a git repository"
    git -C "$REPO" fetch -q origin
    [ "$(git -C "$REPO" rev-parse main)" = "$(git -C "$REPO" rev-parse origin/main)" ] \
      || die "local main != origin/main ($FORK); push or pull first"
  else
    mkdir -p "$(dirname "$REPO")"
    [ -d "$REPO/.git" ] || git clone -q "$FORK" "$REPO" \
      || die "failed to clone $FORK into $REPO"
    git -C "$REPO" remote set-url origin "$FORK"
    git -C "$REPO" fetch -q origin && git -C "$REPO" checkout -q -B main origin/main
    echo "client code: $(git -C "$REPO" log --oneline -1)"
  fi
}

read_key() {
  local k
  k=$(op read -n "op://$OP_VAULT/$OP_ITEM/password") || die "1Password read failed"
  [[ $k =~ ^[0-9a-f]{64}$ ]] || die "1Password key is not 64 hex chars"
  printf %s "$k"
}

new_key() {
  if op item get "$OP_ITEM" --vault "$OP_VAULT" >/dev/null 2>&1; then
    op item delete "$OP_ITEM" --vault "$OP_VAULT" --archive
  fi
  # Key travels env -> stdin, never argv or disk.
  KEY=$(openssl rand -hex 32) TITLE="$OP_ITEM" python3 -c '
import json, os
print(json.dumps({"title": os.environ["TITLE"], "category": "PASSWORD", "fields": [
  {"id": "password", "type": "CONCEALED", "purpose": "PASSWORD", "label": "password", "value": os.environ["KEY"]},
  {"id": "notesPlain", "type": "STRING", "purpose": "NOTES", "label": "notesPlain",
   "value": "satmux TLS 1.3 PSK (256-bit hex). Server copy: server:~/.config/satmux/psk. Rotate: satmux.sh rotate"}]}))
' | op item create --vault "$OP_VAULT" - >/dev/null || die "1Password create failed (old key, if any, is in Archive)"
  echo "new key stored in 1Password $OP_VAULT/$OP_ITEM"
}

push_key() {
  local k
  k=$(read_key)
  printf %s "$k" | ssh server 'set -e; umask 077; d=~/.config/satmux; mkdir -p "$d"; chmod 700 "$d"
    t=$(mktemp "$d/.psk.XXXXXX"); cat > "$t"
    grep -qxE "[0-9a-f]{64}" "$t" || { rm -f "$t"; echo "rejected malformed key" >&2; exit 1; }
    chmod 400 "$t"; mv -f "$t" "$d/psk"'
  echo "key installed at server:~/.config/satmux/psk (0400)"
}

restart_server() {
  ssh server 'systemctl --user daemon-reload && systemctl --user enable -q satmux && systemctl --user restart satmux
    sleep 1.5; echo "server: $(systemctl --user is-active satmux) | $(journalctl --user -u satmux -n 1 -o cat)"
    lsmod | grep -q "^tcp_bbr" || echo "server: WARNING tcp_bbr not loaded (falls back to cubic)"'
}

cmd_setup() {
  sync_repo
  op item get "$OP_ITEM" --vault "$OP_VAULT" >/dev/null 2>&1 || new_key
  ssh server "sh -s -- '$FORK'" <<'REMOTE'
set -e
fork="$1"
r="$HOME/.local/share/satmux"
mkdir -p "$(dirname "$r")"
[ -d "$r/.git" ] || git clone -q "$fork" "$r"
git -C "$r" remote set-url origin "$fork"
git -C "$r" fetch -q origin && git -C "$r" checkout -q -B main origin/main
echo "server code: $(git -C "$r" log --oneline -1)"
REMOTE
  push_key
  ssh server "mkdir -p ~/.config/systemd/user && cat > ~/.config/systemd/user/satmux.service" <<EOF
# satmux ground relay. Managed by satmux.sh on the Mac.
[Unit]
Description=satmux ground relay
After=network-online.target

[Service]
ExecStart=/bin/sh -c "SATMUX_PSK=\$(cat %h/.config/satmux/psk) exec /usr/bin/python3 -u %h/.local/share/satmux/satmux.py server --host 0.0.0.0 --port $PORT"
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
UMask=0077

[Install]
WantedBy=default.target
EOF
  restart_server
}

cmd_rotate() {
  new_key
  push_key
  restart_server
  running && echo "client still holds the old key: run '$0 off && $0 on'"
  return 0
}

cmd_on() {
  if running; then echo "client already running"; cmd_status; return; fi
  python3 -c 'import ssl, sys; sys.exit(not hasattr(ssl.SSLContext, "set_psk_client_callback"))' \
    || die "python3 is $(python3 -V 2>&1); need >= 3.13"
  ensure_repo
  local k
  k=$(read_key)
  mkdir -p "$STATE"
  SATMUX_PSK="$k" nohup python3 -u "$REPO/satmux.py" client \
    --host "$HOST" --port "$PORT" --carriers "$CARRIERS" >"$LOG" 2>&1 &
  echo $! >"$PIDF"
  # A GEO handshake is a few seconds; wait for the first carrier or process death.
  for _ in $(seq 60); do
    grep -q READY "$LOG" && break
    running || { tail -5 "$LOG" >&2; rm -f "$PIDF"; die "client exited"; }
    sleep 0.5
  done
  if ! grep -q READY "$LOG"; then
    kill "$(cat "$PIDF")"; rm -f "$PIDF"
    die "no carrier reached $HOST:$PORT in 30s; system proxy left untouched"
  fi
  "$REPO/bin/satmux-macos" on "$HOST"
}

cmd_off() {
  ensure_repo
  "$REPO/bin/satmux-macos" off
  if running; then kill "$(cat "$PIDF")"; fi
  rm -f "$PIDF"
}

cmd_status() {
  if running; then
    local n
    n=$(lsof -nP -a -p "$(cat "$PIDF")" -iTCP -sTCP:ESTABLISHED 2>/dev/null | grep -c ":$PORT" || true)
    echo "client: pid $(cat "$PIDF"), $n/$CARRIERS carriers up"
  else
    echo "client: stopped"
  fi
  echo "macOS proxy: SOCKS $(networksetup -getsocksfirewallproxy Wi-Fi | awk '/^Enabled/{print $2}') | git http.proxy $(git config --global --get http.proxy || echo unset)"
  echo "server: $(ssh -o ConnectTimeout=5 -o BatchMode=yes server 'systemctl --user is-active satmux' 2>/dev/null || echo unreachable)"
}

case "${1:-status}" in
  setup) cmd_setup ;;
  rotate) cmd_rotate ;;
  on) cmd_on ;;
  off) cmd_off ;;
  status) cmd_status ;;
  *) die "usage: $0 {setup|rotate|on|off|status}" ;;
esac
