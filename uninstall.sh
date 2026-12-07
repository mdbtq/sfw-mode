#!/bin/bash
set -euo pipefail
BASE="/Library/Application Support/SFW Mode"
APP="/Applications/SFW Mode.app"
LABEL=com.mdbtq.sfw-mode.daemon
PYTHON=/Library/Developer/CommandLineTools/usr/bin/python3
# launchctl bootout returns before the job has finished tearing down.
wait_for_bootout() {
  for _ in {1..20}; do
    sudo launchctl print "system/$LABEL" >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  return 1
}
if [[ ! -f "$BASE/.sfw-mode-install" || "$(cat "$BASE/.sfw-mode-install")" != "$(id -u)" ]]; then
  echo "No matching installation for this user." >&2; exit 1
fi
# Preserve the user's policy and domain list in private backups.
BACKUP=""
STAMP="$(date +%Y%m%d-%H%M%S)"
for FILE in policy.json domains.txt; do
  if [[ -f "$BASE/config/$FILE" ]]; then
    COPY="$HOME/SFW-Mode-$STAMP-$FILE"
    (umask 077; cp "$BASE/config/$FILE" "$COPY")
    BACKUP="${BACKUP:+$BACKUP, }$COPY"
  fi
done
sudo -v
sudo launchctl bootout "system/$LABEL" 2>/dev/null || true
if ! wait_for_bootout; then
  echo "Could not stop SFW Mode daemon; aborting uninstall." >&2; exit 1
fi
if ! sudo "$PYTHON" -I "$BASE/daemon.py" --cleanup; then
  # Leftover resolver files would point at a stopped responder; restart the daemon so
  # blocking stays consistent until the problem is fixed and uninstall is run again.
  sudo launchctl bootstrap system "/Library/LaunchDaemons/$LABEL.plist" || true
  echo "Could not remove all SFW Mode resolver files; daemon restarted, uninstall aborted." >&2; exit 1
fi
sudo rm -f "/Library/LaunchDaemons/$LABEL.plist"
if [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)" == com.mdbtq.sfw-mode ]]; then
  sudo rm -rf "$APP"
fi
sudo rm -rf "$BASE"
echo "Uninstalled.${BACKUP:+ Backups: $BACKUP}"
