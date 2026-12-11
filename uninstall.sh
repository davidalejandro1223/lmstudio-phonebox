#!/usr/bin/env bash
# Stops and removes the collector (macOS LaunchAgent / LaunchDaemon, or the Linux systemd user service).
# Add --purge to also delete the config (which holds the webhook key), the daily counters and the log.
set -euo pipefail
label="dev.lmstudio-phonebox"
unit="lmstudio-phonebox.service"
purge=0; [ "${1:-}" = "--purge" ] && purge=1

case "$(uname -s)" in
  Darwin)
    launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/$label.plist"
    if [ -f "/Library/LaunchDaemons/$label.plist" ]; then
      sudo launchctl bootout "system/$label" 2>/dev/null || true
      sudo rm -f "/Library/LaunchDaemons/$label.plist"
    fi
    rm -rf "$HOME/Library/Application Support/lmstudio-phonebox"
    [ "$purge" = 0 ] || rm -f "$HOME/Library/Logs/lmstudio-phonebox.log"
    ;;
  Linux)
    systemctl --user disable --now "$unit" 2>/dev/null || true
    rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$unit"
    systemctl --user daemon-reload 2>/dev/null || true
    rm -rf "${XDG_DATA_HOME:-$HOME/.local/share}/lmstudio-phonebox"
    # linger is left as it is: other services of yours may rely on it (sudo loginctl disable-linger to turn it off)
    ;;
  *) echo "Unsupported system (on Windows use uninstall.ps1)."; exit 1 ;;
esac
if [ "$purge" = 1 ]; then
  rm -rf "$HOME/.config/lmstudio-phonebox" "$HOME/.cache/lmstudio-phonebox"
fi
echo "Removed the LM Studio -> PhoneBox collector."
