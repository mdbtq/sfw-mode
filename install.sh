#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin || "$(id -u)" == 0 ]]; then
  echo "Run as your regular user on macOS 13 or later (not sudo)." >&2
  exit 1
fi
# Use Apple's root-owned CLT Python, not a user-writable Homebrew executable.
PYTHON=/Library/Developer/CommandLineTools/usr/bin/python3
if [[ ! -x "$PYTHON" ]] || ! "$PYTHON" -I -c 'import sys; assert sys.version_info >= (3,9)'; then
  echo "Install Apple Command Line Tools: xcode-select --install" >&2
  exit 1
fi
if [[ "$(stat -f %u "$PYTHON")" != 0 ]]; then
  echo "The CLT interpreter is not root-owned." >&2
  exit 1
fi
xcrun --find swiftc >/dev/null
BASE="/Library/Application Support/SFW Mode"
LABEL=com.mdbtq.sfw-mode.daemon
PLIST="/Library/LaunchDaemons/$LABEL.plist"
# launchctl bootout returns before the job has finished tearing down.
wait_for_bootout() {
  for _ in {1..20}; do
    sudo launchctl print "system/$LABEL" >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  return 1
}
APP="/Applications/SFW Mode.app"
USER_ID="$(id -u)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/SFW Mode.app/Contents/MacOS"
cp Sources/Info.plist "$WORK/SFW Mode.app/Contents/Info.plist"
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -parse-as-library -O \
  Sources/SFWMode.swift -o "$WORK/SFW Mode.app/Contents/MacOS/SFWMode"
codesign --force --sign - "$WORK/SFW Mode.app"
cat > "$WORK/daemon.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array>
<string>$PYTHON</string><string>-I</string><string>$BASE/daemon.py</string><string>--uid</string><string>$USER_ID</string>
</array>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/>
<key>ThrottleInterval</key><integer>5</integer>
<key>EnvironmentVariables</key><dict><key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
</dict></plist>
PLIST
plutil -lint "$WORK/daemon.plist"
# Refuse to overwrite another application's files.
if [[ -e "$BASE" && ! -f "$BASE/.sfw-mode-install" ]] || [[ -L "$BASE" ]]; then
  echo "Existing unrecognized service directory. Aborting." >&2; exit 1
fi
if [[ -e "$APP" ]] && [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)" != com.mdbtq.sfw-mode ]]; then
  echo "Existing unrecognized application. Aborting." >&2; exit 1
fi
if [[ -e "$BASE/.sfw-mode-install" && "$(cat "$BASE/.sfw-mode-install")" != "$USER_ID" ]]; then
  echo "SFW Mode belongs to another local user." >&2; exit 1
fi
sudo -v
sudo install -d -o root -g wheel -m 755 "$BASE"
printf '%s\n' "$USER_ID" > "$WORK/owner"
sudo install -o root -g wheel -m 644 "$WORK/owner" "$BASE/.sfw-mode-install"
sudo install -d -o "$USER_ID" -g "$(id -g)" -m 700 "$BASE/config"
if [[ ! -e "$BASE/config/policy.json" ]]; then
  (umask 077; cat > "$BASE/config/policy.json" <<'JSON'
{"mode":"auto","days":[1,2,3,4,5],"start":"08:00","end":"17:30","schedule_enabled":true,"networks":[]}
JSON
)
fi
# Domains live in their own text file; carry over the list from a 0.1 policy.json.
if [[ ! -e "$BASE/config/domains.txt" ]]; then
  (umask 077; "$PYTHON" -I - "$BASE/config/policy.json" > "$BASE/config/domains.txt" <<'PY'
import json, sys
print("# SFW Mode blocked domains")
print("# One domain per line; each includes all its subdomains. Text after # is ignored.")
try:
    legacy = json.load(open(sys.argv[1])).get("domains", [])
except (OSError, ValueError, AttributeError):
    legacy = []
for domain in legacy if isinstance(legacy, list) else []:
    if isinstance(domain, str) and domain.strip() and "\n" not in domain:
        print(domain.strip())
PY
)
fi
sudo launchctl bootout "system/$LABEL" 2>/dev/null || true
if ! wait_for_bootout; then
  echo "Could not stop the running SFW Mode daemon; aborting install." >&2; exit 1
fi
sudo install -o root -g wheel -m 644 Sources/daemon.py "$BASE/daemon.py"
sudo install -o root -g wheel -m 644 "$WORK/daemon.plist" "$PLIST"
# Replace only our own previously identified bundle.
if [[ -e "$APP" ]]; then
  sudo /bin/rm -rf "$APP"
fi
sudo ditto "$WORK/SFW Mode.app" "$APP"
sudo chown -R root:wheel "$APP"
sudo launchctl enable "system/$LABEL"
sudo launchctl bootstrap system "$PLIST"
open "$APP"
echo "Installed. Use the shield icon in the menu bar."
