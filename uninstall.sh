#!/usr/bin/env bash
# Stops and removes the collector (LaunchAgent or LaunchDaemon). Add --purge to also delete the config
# (which holds the webhook key), the daily counters and the log.
set -euo pipefail
label="dev.lmstudio-phonebox"
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$label.plist"
if [ -f "/Library/LaunchDaemons/$label.plist" ]; then
  sudo launchctl bootout "system/$label" 2>/dev/null || true
  sudo rm -f "/Library/LaunchDaemons/$label.plist"
fi
rm -rf "$HOME/Library/Application Support/lmstudio-phonebox"
if [ "${1:-}" = "--purge" ]; then
  rm -rf "$HOME/.config/lmstudio-phonebox" "$HOME/.cache/lmstudio-phonebox" "$HOME/Library/Logs/lmstudio-phonebox.log"
fi
echo "Removed $label."
