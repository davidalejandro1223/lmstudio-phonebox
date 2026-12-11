#!/usr/bin/env bash
# Installs the LM Studio -> PhoneBox collector as a service that starts by itself and restarts if it dies.
# macOS: launchd. Linux: a systemd user service. (Windows: install.ps1.)
#
#   ./install.sh            # asks for the PhoneBox address and webhook key
#   PHONEBOX_URL=https://192.168.1.10:8766 WEBHOOK_KEY=... PHONEBOX_CERT_SHA256=... ./install.sh   # unattended
#   PHONEBOX_URL=http://127.0.0.1:8765 ./install.sh   # PhoneBox on this same computer: no key or certificate needed
#
# macOS only:
#   --agent    LaunchAgent: runs while you are logged in to the Mac's desktop (no sudo)
#   --daemon   LaunchDaemon run as you: starts at boot with nobody logged in (asks for sudo once).
#              The default when nobody is logged in to the desktop (a headless LM Studio server).
# Linux: the service starts with your session; for a server where you never log in it enables "linger" so it
# starts at boot (may ask for your password through polkit).
#
# Run it on the computer where LM Studio runs, as your own user (not with sudo).
set -euo pipefail

label="dev.lmstudio-phonebox"
unit="lmstudio-phonebox.service"
here="$(cd "$(dirname "$0")" && pwd)"
os="$(uname -s)"
case "$os" in
  Darwin) app_dir="$HOME/Library/Application Support/lmstudio-phonebox"; logf="$HOME/Library/Logs/lmstudio-phonebox.log" ;;
  Linux) app_dir="${XDG_DATA_HOME:-$HOME/.local/share}/lmstudio-phonebox"; logf="" ;;
  *) echo "Unsupported system $os (on Windows use install.ps1)."; exit 1 ;;
esac
cfg_dir="$HOME/.config/lmstudio-phonebox"
cfg="$cfg_dir/config.json"
mode=""
case "${1:-}" in --agent) mode=agent ;; --daemon) mode=daemon ;; "") ;; *) echo "Unknown option $1"; exit 1 ;; esac
[ "$(id -u)" != 0 ] || { echo "Run it as your own user, not root: it asks for sudo when it needs it."; exit 1; }
[ -z "$mode" ] || [ "$os" = Darwin ] || { echo "--agent / --daemon are for macOS."; exit 1; }
py="$(command -v python3 || true)"
if [ -z "$py" ]; then
  if [ "$os" = Darwin ]; then echo "python3 not found: install the Xcode command line tools (xcode-select --install)."
  else echo "python3 not found: install it with your package manager."; fi
  exit 1
fi
"$py" -c 'import sys; sys.exit(sys.version_info < (3, 9))' || { echo "Python 3.9 or newer is needed ($py)."; exit 1; }
[ -x "$HOME/.lmstudio/bin/lms" ] || command -v lms >/dev/null || echo "! lms not found: open LM Studio once, or set lms_path in $cfg"

mkdir -p "$app_dir" "$cfg_dir"
install -m 755 "$here/lmstudio_phonebox.py" "$app_dir/lmstudio_phonebox.py"

if [ ! -f "$cfg" ]; then
  url="${PHONEBOX_URL:-}"
  key="${WEBHOOK_KEY:-}"
  if [ -z "$url" ]; then read -r -p "PhoneBox address (e.g. https://192.168.1.10:8766): " url; fi
  fp=""
  case "$url" in
    https://*)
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
      fi ;;
    http://127.0.0.1:*|http://localhost:*) echo "PhoneBox on this computer: no key or certificate needed." ;;
    *) echo "Use https://<PhoneBox PC>:8766 (or http://127.0.0.1:8765 when PhoneBox runs on this computer)."; exit 1 ;;
  esac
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

if [ "$os" = Linux ]; then
  command -v systemctl >/dev/null || { echo "systemd not found: run $app_dir/lmstudio_phonebox.py from your own init system."; exit 1; }
  udir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  mkdir -p "$udir"
  # systemd needs the paths quoted when they hold spaces
  cat > "$udir/$unit" <<EOF
[Unit]
Description=LM Studio -> PhoneBox collector
After=network-online.target
Wants=network-online.target

[Service]
ExecStart="$py" "$app_dir/lmstudio_phonebox.py" --config "$cfg"
Restart=always
RestartSec=30

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable "$unit" >/dev/null
  systemctl --user restart "$unit"
  if [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != yes ]; then
    echo "Letting the service start at boot without logging in (loginctl enable-linger):"
    loginctl enable-linger "$(id -un)" || echo "! Could not enable linger: the service then starts when you log in. Run: sudo loginctl enable-linger $(id -un)"
  fi
  echo "Installed and started ($unit, systemd user service)."
  echo "Status:  systemctl --user status $unit     Log:  journalctl --user -u $unit -f"
  echo "Test a single push:  \"$py\" \"$app_dir/lmstudio_phonebox.py\" --config \"$cfg\" --once"
  exit 0
fi

mkdir -p "$HOME/Library/Logs"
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
