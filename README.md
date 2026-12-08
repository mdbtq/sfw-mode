# SFW Mode

[![CI](https://github.com/mdbtq/sfw-mode/actions/workflows/ci.yml/badge.svg)](https://github.com/mdbtq/sfw-mode/actions/workflows/ci.yml)

A local macOS menu bar utility that keeps chosen domains unreachable during working hours or on work networks. No subscription, external DNS service, telemetry, or third-party Python dependencies.

## What it does

- **Follow Schedule:** block configured domains when the schedule OR a saved network fingerprint matches.
- **Block Always:** block them regardless of schedule or network.
- **Pause Blocking:** remove SFW Mode's scoped resolver entries.
- Configure weekdays, local 24-hour time and overnight schedules in the menu bar; keep the domain suffixes in a plain text file.
- Add the current default gateway fingerprint from the menu bar. This works with Wi-Fi or wired Ethernet when IPv4 and the gateway's MAC are visible in the system's routing/ARP cache. Each saved network gets a name: the Wi-Fi name when the app may read it (see below), otherwise one you type.
- Continue running the policy when the menu bar app is closed, the user logs out or the Mac restarts.
- Optionally start the menu bar app at login.

No domains are configured initially. Default schedule is Monday–Friday, 08:00–17:30 in the Mac's local time zone. A domain such as `example.com` includes `example.com` and all its subdomains. `*.example.com` is normalized to the same suffix, not a wildcard excluding the apex. The same domain list applies to both triggers.

## Requirements

- macOS 13 Ventura or later; Apple Silicon or Intel.
- Apple Command Line Tools (includes Swift and Python >= 3.9). No paid Apple Developer membership.
- An administrator account, permission to modify local DNS configuration, and no conflicting managed device restrictions. Do not install on a device you are not authorized to administer.

This is version **0.2.0**, a source distribution: you build the app on your own Mac. CI runs the backend tests and compiles the app on macOS; DNS routing has no automated test, so run the verification steps below on a non-sensitive network before relying on it.

## Install

In Terminal:

```bash
xcode-select --install  # only if Command Line Tools are not already installed
git clone https://github.com/mdbtq/sfw-mode.git
cd sfw-mode
./install.sh
```

Run the install script as your ordinary macOS user, not as root. It compiles SwiftUI using `swiftc`, ad-hoc signs the app and requests administrator authorization to install the service. It installs:

- `/Applications/SFW Mode.app`
- `/Library/Application Support/SFW Mode/` (service, policy, domain list and status)
- `/Library/LaunchDaemons/com.mdbtq.sfw-mode.daemon.plist`

The installer uses the root-owned Apple CLT Python interpreter, not your Homebrew or virtualenv Python. If you only have full Xcode installed and lack separate CLT Python, install the Command Line Tools first. Re-running installation for the same account preserves the existing policy and domain list; it replaces the app and service. Upgrading from 0.1 moves the domains from the policy into `domains.txt`. A single local account controls the machine-wide policy.

Click the eye in the menu bar, click **Edit Domains…** to add domains (see below), expand **Schedule** to choose days and hours, and optionally expand **Networks** and click **Add Current Network**. Every change saves itself within a second; an invalid time is reported in the panel and not saved until you correct it. Collapsed, both sections show a one-line summary, and the switch beside **Schedule** turns it on or off. The top of the panel says whether domains are blocked right now and why; the two buttons below it switch to the other modes. Changes are evaluated on the daemon's next polling cycle (normally several seconds). Enable **Open at Login** if desired. Quitting only closes the UI.

## Blocked domains file

The domains live in `/Library/Application Support/SFW Mode/config/domains.txt`, owned by you. **Edit Domains…** in the menu bar opens it in your default text editor (and recreates it if it was deleted); any editor works.

```text
# Lines starting with # and text after # are ignored.
example.com          # also blocks www.example.com and every other subdomain
*.example.org        # same as example.org
```

- One domain per line, at most 200. No URLs, ports or `.local` names.
- The daemon rereads the file on every polling cycle, so a saved change applies within seconds. The tooltip of **Edit Domains…** shows how many domains it read.
- An invalid line is skipped and reported in the panel by line number; the other domains still apply.
- If the file cannot be read (missing, a symlink, not owned by you, not UTF-8, over 64 KiB), the daemon keeps the last list it read and shows a warning.

## Verification — before adding private domains

1. On a trusted network, add `example.com` to `domains.txt`, save the file, click **Block Always**, then wait for the panel to show **Blocking 1 domain(s)**.
2. Inspect the OS DNS configuration:

   ```bash
   scutil --dns
   ```

   Expect an entry for `example.com` with nameserver 127.0.0.1 and port 15353.
3. Verify the local responder itself (this does not prove macOS's system DNS path):

   ```bash
   dig @127.0.0.1 -p 15353 example.com A
   dig @127.0.0.1 -p 15353 example.com AAAA
   dig @127.0.0.1 -p 15353 example.com A +tcp
   ```

   Expect NXDOMAIN for all three.
4. Verify through the system resolver (plain `dig example.com` is **not** a valid test of macOS scoped resolution):

   ```bash
   dscacheutil -q host -a name example.com
   dscacheutil -q host -a name www.example.com
   ```

   Expect no address while Block Always is active. Verify an unrelated domain still works. Click **Pause Blocking**, wait for the panel to show **Not blocking** and repeat; normal resolution should return.
5. Verify Follow Schedule across schedule transitions, sleep/wake and network changes with a harmless test domain. If these fail, do not assume filtering is working.
6. Test the applications you actually use, particularly browsers with Secure DNS. Browsers keep their own DNS cache (about a minute) and reuse open connections, so restart the browser or wait a minute after a mode or schedule change before judging the result.

## Operation and architecture

- **Native UI:** SwiftUI `MenuBarExtra`, system light/dark appearance, status, input validation, login item through ServiceManagement.
- **Policy engine:** Python standard library, supervised by `launchd`. The daemon checks time and network every few seconds and continues even when the UI quits. No shell interpretation of configuration.
- **Scoped DNS:** Creates only marked files under `/etc/resolver`, each using a local UDP/TCP DNS responder on 127.0.0.1:15353. This uses macOS's domain-specific resolver mechanism, without changing the default DNS servers, installing a profile, proxying normal DNS or using an external provider. The local responder returns NXDOMAIN and never forwards requests; each TCP client gets a bounded time slot so a stalled connection cannot block others. Changes trigger a best-effort system DNS-cache flush, repeated on the next polling cycle because macOS loads `/etc/resolver` changes asynchronously. Browser DNS caches and already-open connections are not flushed (see limitations).
- **Failure handling:** an unreadable or malformed policy keeps the last valid policy, and an unreadable domain list keeps the last list read (with neither yet, the installed resolver files stay). Invalid lines in the domain list are skipped and reported. A failed polling cycle is skipped, which the UI shows as a stale status. If a DNS responder thread stops, the daemon exits so `launchd` restarts it.
- **Network detection:** IPv4 default gateway IP + gateway MAC from existing ARP state. This is not SSID matching or a cryptographically trustworthy network identity. A VPN, IPv6-only network, roaming, gateway replacement or empty ARP cache can make matching unavailable. The panel marks the current network in the saved list and names it in the tooltip of **Add Current Network**; when unknown, the independent schedule still applies. The name beside a saved network is a label only, stored in `policy.json` as `network_names` and never used for matching. macOS reveals the Wi-Fi name only to apps with Location Services access, so the first **Add Current Network** asks for it; the app reads the name and never your location. Without that access, or on Ethernet, the new network opens for you to type a name; the pencil beside a saved network renames it, and its context menu removes it.
- **Security:** Privileged code is installed root-owned; policy and domain list are read from the authenticated local owner's directory with bounded size, regular-file/ownership checks and no symlink following. No commands are built from domain strings. The daemon listens on loopback only. Existing unrelated /etc/resolver files are not overwritten. Configuration conflicts and stale service status produce a warning. No query logging or analytics.

### Important limitations

This is a **DNS blocker**, not an outbound firewall. It cannot guarantee every request is prevented or hidden from a network administrator. Existing connections (HTTP keep-alive, HTTP/2, QUIC) and cached IP addresses, including browsers' own DNS caches, direct IP traffic, DNS over HTTPS/TLS or application-specific DNS, VPN/MDM resolvers, more-specific DNS configuration, and application fallback behavior may bypass it. There is a transition window when the network or clock changes, especially after sleep. Do not rely on the UI's active count as proof no packets left the computer; it reflects installed resolver files, not measured packet traffic. A failed responder can leave domains temporarily unavailable; the system daemon is supervised, and the uninstall procedure removes its marked files.

Ordinary browsing and corporate DNS continue using the system's usual resolver. SFW Mode does not change network monitoring or company firewall settings. Verify corporate policies before deployment.

## Uninstall

For a clean removal, click **Pause Blocking** and disable **Open at Login**, then quit the menu bar app.

From the cloned directory:

```bash
./uninstall.sh
```

This backs up the policy and domain list into your home directory (if they exist), stops the daemon, removes only the exact resolver files created by SFW Mode, flushes DNS caches and removes the installed application and service. If a file was manually altered, the script leaves it alone rather than guessing ownership. If the resolver files cannot be removed (for example because `/etc/resolver` has unsafe permissions), the script restarts the daemon and aborts, so no resolver file is left pointing at a stopped responder; fix the cause and run it again. Review `scutil --dns` afterward.

## Development and tests

```bash
make test/all     # backend unit tests
make lint         # shell syntax and plist checks
make build/app    # compile the app into ./build without installing
```

Run `make` for the full list of targets.

Tests exercise boundaries, overnight intervals, weekday/network OR matching, manual modes, domain list parsing (comments, invalid lines, the limit), symlink handling, unreadable domain lists, unreadable and deeply nested policies, existing resolver preservation, cleanup, the repeated cache flush, both UDP and TCP loopback responses, and a slow TCP client not blocking others. Run them with the daemon's interpreter too (`/Library/Developer/CommandLineTools/usr/bin/python3 -m unittest discover -s tests`): some failure modes differ between Python versions. No test touches actual system resolver configuration.

## Contributing and security

Issues and pull requests are welcome. Report security problems privately as described in [SECURITY.md](SECURITY.md), not in a public issue.

## License

[MIT](LICENSE)

## References

- `man 5 resolver` (macOS domain-specific DNS client configuration)
- `man launchctl`, `man launchd.plist`
- Apple's ServiceManagement API for login item registration
