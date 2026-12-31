#!/usr/bin/env bash
# Install taps on this machine and start its page; everything else is then set up there.
#
# Run it from its place in a clone of the repository (Taps/scripts), as the user the service will run as (not root). It asks before each
# step that needs sudo. Safe to run again: it keeps an existing config and redoes only what is missing.
# What has to be installed first: docs/install.md.
#
#   scripts/install.sh            ask before each system step
#   scripts/install.sh --yes      do every step without asking
set -euo pipefail

YES=0
[[ "${1:-}" == "--yes" ]] && YES=1
REPO="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${TAPS_CONFIG:-$HOME/.config/taps/config.toml}"
PORT=8470
UNIT_DIR="$HOME/.config/systemd/user"

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
ask() {  # ask "question" → 0 for yes
  [[ $YES == 1 ]] && return 0
  read -r -p "$1 [Y/n] " answer
  [[ -z "$answer" || "$answer" =~ ^[Yy] ]]
}
fail() { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

[[ $EUID -ne 0 ]] || fail "Run this as the user the service will run as, not as root."
[[ "$(uname -s)" == "Linux" ]] || fail "taps runs on Linux (it needs BlueZ and systemd)."
command -v systemctl >/dev/null || fail "systemd is needed: docs/install.md."
UV="$(command -v uv || true)"
[[ -n "$UV" ]] || UV="$HOME/.local/bin/uv"
[[ -x "$UV" ]] || fail "uv is needed: curl -LsSf https://astral.sh/uv/install.sh | sh (docs/install.md)."

say "1. The program"
"$UV" sync --project "$REPO" --extra telegram --extra phone
echo "Installed in $REPO"

say "2. The config"
if [[ -f "$CONFIG" ]]; then
  echo "Keeping $CONFIG"
else
  URL=""
  if command -v tailscale >/dev/null && DNS="$(tailscale status --json 2>/dev/null | "$UV" run --no-sync --project "$REPO" python -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null)" && [[ -n "$DNS" ]]; then
    URL="https://$DNS:$PORT"
  fi
  TOKEN="$("$UV" run --no-sync --project "$REPO" taps token)"
  mkdir -p "$(dirname "$CONFIG")"
  umask 077
  cat > "$CONFIG" <<EOF
[web]
listen = "127.0.0.1:$PORT"
token = "$TOKEN"
url = "$URL"
EOF
  chmod 600 "$CONFIG"
  echo "Wrote $CONFIG"
fi

say "3. The phone tap's system settings (sudo)"
if command -v ofonod >/dev/null || [[ -x /usr/sbin/ofonod ]]; then
  POLICY=/etc/dbus-1/system.d/taps-phone.conf
  if [[ -f "$POLICY" ]] && grep -q "user=\"$USER\"" "$POLICY"; then
    echo "oFono already lets $USER in"
  elif ask "Let $USER talk to oFono (calls), in $POLICY?"; then
    sed "s/YOUR_USER/$USER/" "$REPO/contrib/ofono-dbus-policy.conf" | sudo tee "$POLICY" >/dev/null
    sudo systemctl reload dbus
  fi
  MAIN=/etc/bluetooth/main.conf
  if grep -qE '^\s*Class\s*=\s*0x200420' "$MAIN" 2>/dev/null; then
    echo "Bluetooth already says it is a car kit"
  elif ask "Make this machine's Bluetooth a car kit (Class = 0x200420 in $MAIN; restarts Bluetooth for a moment)?"; then
    if grep -qE '^\s*#?\s*Class\s*=' "$MAIN"; then
      sudo sed -i -E 's/^\s*#?\s*Class\s*=.*/Class = 0x200420/' "$MAIN"
    else
      sudo sed -i '/^\[General\]/a Class = 0x200420' "$MAIN"
    fi
    sudo systemctl restart bluetooth
  fi
else
  echo "oFono is not installed: the phone tap needs bluez, ofono and bluez-obexd (docs/install.md). Skipping."
fi

say "4. Starting with the machine"
if [[ "$(loginctl show-user "$USER" -p Linger --value 2>/dev/null)" == "yes" ]]; then
  echo "Lingering is on for $USER"
elif ask "Let $USER's services run without a login (loginctl enable-linger, sudo)?"; then
  sudo loginctl enable-linger "$USER"
fi
mkdir -p "$UNIT_DIR"
cat > "$UNIT_DIR/taps.service" <<EOF
[Unit]
Description=TaoS Taps: the page, its API and the taps
Wants=obex.service network-online.target
After=obex.service network-online.target

[Service]
WorkingDirectory=$REPO
ExecStart=$UV run --no-sync --project $REPO taps serve
Restart=always
RestartSec=15

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload
systemctl --user enable taps >/dev/null 2>&1
systemctl --user restart taps
echo "The service runs: systemctl --user status taps, journalctl --user -u taps -f"

say "5. Reaching the page"
URL="$(sed -n 's/^url = "\(.*\)"/\1/p' "$CONFIG" | head -1)"
if [[ "$URL" == https://*.ts.net:* ]] && command -v tailscale >/dev/null; then
  if ask "Publish the page on your Tailscale network as $URL (tailscale serve, sudo)?"; then
    sudo tailscale serve --bg --https="$PORT" "http://127.0.0.1:$PORT" >/dev/null
  fi
fi
for _ in $(seq 1 20); do
  curl -fs -o /dev/null "http://127.0.0.1:$PORT/" && break
  sleep 1
done
curl -fs -o /dev/null "http://127.0.0.1:$PORT/" || fail "The page does not answer: journalctl --user -u taps"

TOKEN="$(sed -n 's/^token = "\(.*\)"/\1/p' "$CONFIG" | head -1)"
say "Done. Open the page and finish there:"
echo "  ${URL:-http://127.0.0.1:$PORT (on this machine; see docs/install.md to reach it from elsewhere)}"
echo "  token: $TOKEN"
echo "Keep the token in a password manager; it is also the [web] token in $CONFIG."
