#!/usr/bin/env bash
# Installs the LM Studio -> PhoneBox collector as a launchd service on macOS (starts by itself, restarts if it dies).
#
#   ./install.sh            # asks for the PhoneBox address and webhook key
#   ./install.sh --agent    # LaunchAgent: runs while you are logged in to the Mac's desktop (no sudo)
#   ./install.sh --daemon   # LaunchDaemon run as you: starts at boot with nobody logged in (asks for sudo once).
#                           # The default when nobody is logged in to the desktop (a headless LM Studio server).
#   PHONEBOX_URL=https://192.168.1.10:8766 WEBHOOK_KEY=... PHONEBOX_CERT_SHA256=... ./install.sh   # unattended
#
# Run it on the Mac where LM Studio runs, as your own user (not with sudo).
set -euo pipefail

label="dev.lmstudio-phonebox"
here="$(cd "$(dirname "$0")" && pwd)"
app_dir="$HOME/Library/Application Support/lmstudio-phonebox"
cfg_dir="$HOME/.config/lmstudio-phonebox"
cfg="$cfg_dir/config.json"
mode=""
case "${1:-}" in --agent) mode=agent ;; --daemon) mode=daemon ;; "") ;; *) echo "Unknown option $1"; exit 1 ;; esac
[ "$(id -u)" != 0 ] || { echo "Run it as your own user, not root: it asks for sudo when it needs it."; exit 1; }
logf="$HOME/Library/Logs/lmstudio-phonebox.log"
py="$(command -v python3 || true)"

[ "$(uname -s)" = Darwin ] || { echo "This installer is for macOS (launchd)."; exit 1; }
[ -n "$py" ] || { echo "python3 not found: install the Xcode command line tools (xcode-select --install)."; exit 1; }
[ -x "$HOME/.lmstudio/bin/lms" ] || echo "! ~/.lmstudio/bin/lms not found: open LM Studio once, or set lms_path in $cfg"

mkdir -p "$app_dir" "$cfg_dir" "$HOME/Library/Logs"
install -m 755 "$here/lmstudio_phonebox.py" "$app_dir/lmstudio_phonebox.py"

if [ ! -f "$cfg" ]; then
  url="${PHONEBOX_URL:-}"
  key="${WEBHOOK_KEY:-}"
  if [ -z "$url" ]; then read -r -p "PhoneBox address (e.g. https://192.168.1.10:8766): " url; fi
  if [ -z "$key" ]; then read -r -s -p "PhoneBox webhook key (Settings > General > Wi-Fi & Tailscale): " key; echo; fi
  fp="$("$py" "$app_dir/lmstudio_phonebox.py" --fingerprint "$url")"
  echo "PhoneBox certificate SHA-256: $fp"
  echo "  (check it on the PhoneBox PC:  echo | openssl s_client -connect 127.0.0.1:8766 2>/dev/null | openssl x509 -noout -fingerprint -sha256)"
  want="$(printf '%s' "${PHONEBOX_CERT_SHA256:-}" | tr 'A-F' 'a-f' | tr -cd '0-9a-f')"
  if [ -n "$want" ]; then
    [ "$want" = "$fp" ] || { echo "Certificate does not match PHONEBOX_CERT_SHA256. Stopped."; exit 1; }
  else
    read -r -p "Pin this certificate? [y/N] " yn
    case "$yn" in [Yy]*) ;; *) echo "Stopped, nothing pinned."; exit 1 ;; esac
  fi
  umask 077
  URL="$url" KEY="$key" FP="$fp" "$py" - "$cfg" <<'PY'
import json, os, sys
cfg = {"phonebox_url": os.environ["URL"], "webhook_key": os.environ["KEY"], "cert_sha256": os.environ["FP"],
       "push_key": "lmstudio", "notify_model_changes": True}
with open(sys.argv[1], "w") as f:
    json.dump(cfg, f, indent=2)
PY
  chmod 600 "$cfg"
  echo "Config written to $cfg"
else
  echo "Keeping existing config $cfg"
fi

if [ -z "$mode" ]; then
  # who owns the console: root means nobody is logged in to the desktop, so a LaunchAgent would never start
  if [ "$(stat -f %Su /dev/console 2>/dev/null)" = "$(id -un)" ]; then mode=agent; else mode=daemon; fi
fi

uid="$(id -u)"
tmp_plist="$(mktemp)"
trap 'rm -f "$tmp_plist"' EXIT
{
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
EOF
  if [ "$mode" = daemon ]; then
    cat <<EOF
  <key>UserName</key><string>$(id -un)</string>
  <key>GroupName</key><string>$(id -gn)</string>
  <key>EnvironmentVariables</key>
  <dict><key>HOME</key><string>$HOME</string></dict>
EOF
  fi
  cat <<EOF
  <key>ProgramArguments</key>
  <array>
    <string>$py</string>
    <string>$app_dir/lmstudio_phonebox.py</string>
    <string>--config</string><string>$cfg</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$logf</string>
  <key>StandardErrorPath</key><string>$logf</string>
</dict>
</plist>
EOF
} > "$tmp_plist"
plutil -lint "$tmp_plist" >/dev/null

# remove an earlier install in either mode
launchctl bootout "gui/$uid/$label" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$label.plist"
if [ -f "/Library/LaunchDaemons/$label.plist" ]; then
  sudo launchctl bootout "system/$label" 2>/dev/null || true
  sudo rm -f "/Library/LaunchDaemons/$label.plist"
fi

if [ "$mode" = daemon ]; then
  echo "Installing a LaunchDaemon (starts at boot, runs as $(id -un)); sudo asks for your password:"
  sudo install -m 644 -o root -g wheel "$tmp_plist" "/Library/LaunchDaemons/$label.plist"
  sudo launchctl bootstrap system "/Library/LaunchDaemons/$label.plist"
  where="system/$label"
else
  mkdir -p "$HOME/Library/LaunchAgents"
  install -m 644 "$tmp_plist" "$HOME/Library/LaunchAgents/$label.plist"
  launchctl bootstrap "gui/$uid" "$HOME/Library/LaunchAgents/$label.plist"
  where="gui/$uid/$label"
fi
echo "Installed and started ($where). Log: $logf"
echo "Status:  launchctl print $where | grep state"
echo "Test a single push:  $py \"$app_dir/lmstudio_phonebox.py\" --once"
