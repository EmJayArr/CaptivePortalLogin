# Captive Portal Login

A NetworkManager dispatcher script that automatically authenticates to a Cisco ISE
captive portal when a configured Wi-Fi network comes up.

When you join a configured guest Wi-Fi network that requires a web login, this script
detects the captive portal, submits the stored credentials, walks through the Cisco ISE
Central Web Authentication (CWA) flow, and verifies that network access was granted
— all without a browser.

I designed (read: put way too much time into) this script for one particular network 
I have to use fairly often, but I imagine it may potentially be helpful to others.

## TL;DR

Minimum steps to get it working:

1. **Install the script** into the dispatcher directory:
   ```sh
   chmod u=rwx,og=rx ./04-CaptivePortal.sh
   sudo cp ./04-CaptivePortal.sh /etc/NetworkManager/dispatcher.d/
   sudo chown root:root /etc/NetworkManager/dispatcher.d/04-CaptivePortal.sh
   ```
2. **Create the credentials file** with one `SSID.username` / `SSID.password` pair
   per network, owned by root and readable only by root:
   ```sh
   sudo tee /etc/NetworkManager/captive-portal-networks.conf > /dev/null <<'EOF'
   GUEST-NETWORK.username=your-username
   GUEST-NETWORK.password=your-password
   EOF
   sudo chown root:root /etc/NetworkManager/captive-portal-networks.conf
   sudo chmod 600 /etc/NetworkManager/captive-portal-networks.conf
   ```
3. **Trigger it** by reconnecting to the Wi-Fi network (or `sudo systemctl restart
   NetworkManager`).
4. **Check the result** in `/tmp/captive_portal_wifilog.txt`.

That's it — no other configuration is required. See the sections below for details,
optional settings, and troubleshooting.

## Features

- Automatic login on NetworkManager `up` events for configured Wi-Fi networks.
- Full Cisco ISE CWA flow: login → continue → DoCoA → CheckCoAStatus.
- Multi-network credential support (one entry per SSID/connection).
- Per-network locking so overlapping NetworkManager events don't race.
- Endpoint discovery from the portal's own HTML/JS, with sensible defaults as a
  fallback.
- Detailed event logging plus optional full HTTP request/response logging.
- A testing mode for running the script manually.

## Full Disclosure - LLMs were used
In an effort to learn and practice using AI tools as well as create something that 
might be useful, LLMs were used for the following:
- Catch my typos/errors
- Line completion suggestions to save my fingers (with mild to moderate success)
- Write most of the README file and some of the commented explanatory information
  (because I couldn't be bothered)
- Make suggestions for improvements that might help others use this (file lock,
  streamlined logging, decide on JSON format for the config file...)
Essentially, anything that would make this helpful for other people to use after I
got it working myself was assisted by LLM tools. Hopefully this script is now useful
for anyone who doesn't live in my brain.

## Requirements

- Linux with NetworkManager.
- `bash`.
- `curl`.
- GNU `grep` with PCRE support (`grep -P`). This is standard on many Linux distros but
  not with busybox or macOS `grep`. In the latter cases, you almost certainly aren't using
  NetworkManager though.
- `flock` (optional). If present, it is used to prevent concurrent login attempts
  for the same network; if absent, the script proceeds without a lock.

## Installation

```sh
# Make it executable and readable, then install it as a dispatcher script.
chmod u=rwx,og=rx ./04-CaptivePortal.sh
sudo cp ./04-CaptivePortal.sh /etc/NetworkManager/dispatcher.d/
sudo chown root:root /etc/NetworkManager/dispatcher.d/04-CaptivePortal.sh
```

NetworkManager runs dispatcher scripts as root. The `04-` prefix controls ordering
relative to other dispatcher scripts. I don't know how much this actually matters, if at all.

## Configuration

Credentials can live in a separate file, but there are variables set in the script that 
will be used in the absence of this file. By default the script reads
`/etc/NetworkManager/captive-portal-networks.conf`:

```sh
sudo tee /etc/NetworkManager/captive-portal-networks.conf > /dev/null <<'EOF'
CH-GUEST.username=your-username
CH-GUEST.password=your-password

Other-Guest-Wifi.username=someuser
Other-Guest-Wifi.password=somepass
EOF
sudo chown root:root /etc/NetworkManager/captive-portal-networks.conf
sudo chmod 600 /etc/NetworkManager/captive-portal-networks.conf
```

The network name (the part before `.username` / `.password`) is matched
case-insensitively against the NetworkManager `CONNECTION_ID`, which for Wi-Fi is
usually the SSID. Any network missing a username or password is ignored with a
warning.

If the config file is missing, unreadable, or empty, the script falls back to the
built-in default credentials and logs a
warning.

## Environment variables

All are optional.

| Variable | Default | Purpose |
| --- | --- | --- |
| `CAPTIVE_PORTAL_CONFIG` | `/etc/NetworkManager/captive-portal-networks.conf` | Path to the credentials file. |
| `CAPTIVE_PORTAL_CHECKER_URL` | `http://networkcheck.kde.org/` | Connectivity check URL. Should return plain text `OK` when online. |
| `CAPTIVE_PORTAL_LOG_RESPONSES` | `1` | Set to `0` to disable full HTTP response logging. |
| `CAPTIVE_PORTAL_RESPONSE_LOG_MAX_BYTES` | `1048576` (1 MiB) | Cap for the response log; older content is trimmed when exceeded. |

### Setting these variables

NetworkManager runs dispatcher scripts as root, and they inherit the environment of
the NetworkManager **daemon** (a systemd service) — not your login shell. As a
result, setting these in `~/.bashrc`, `~/.profile`, `/etc/profile.d/*`, or
`/etc/environment` will **not** reach the script. Although there should not be any
greatly compelling reason to do so, there are two practical ways to change them.

**1. Edit the defaults in the script.** The script reads each value as
`${VAR:-default}`, so changing the default (or adding an explicit assignment above
it) is the simplest approach and takes effect on the next event with no service
restart:

```bash
LOG_ALL_RESPONSES="${CAPTIVE_PORTAL_LOG_RESPONSES:-0}"
RESPONSE_LOG_MAX_BYTES="${CAPTIVE_PORTAL_RESPONSE_LOG_MAX_BYTES:-2097152}"
```

**2. Set them on the NetworkManager service.** Use a systemd drop-in so the daemon
(and therefore its dispatcher children) receives the variables:

```sh
sudo systemctl edit NetworkManager
```

Add:

```ini
[Service]
Environment=CAPTIVE_PORTAL_LOG_RESPONSES=0
Environment=CAPTIVE_PORTAL_RESPONSE_LOG_MAX_BYTES=2097152
```

Then apply it (a restart is required; `daemon-reload` alone won't update the running
process, and the restart briefly drops the connection):

```sh
sudo systemctl daemon-reload
sudo systemctl restart NetworkManager
```

Alternatively, point `EnvironmentFile=` at a file of plain `KEY=VALUE` lines instead
of listing each `Environment=` entry:

```ini
[Service]
EnvironmentFile=/etc/NetworkManager/captive-portal-env.conf
```

## How it works

NetworkManager invokes the script for interface events. For wireless interfaces
(names starting with `w`) it launches a background worker (NetworkManager times out
dispatcher scripts after a few seconds).

On an `up` event the worker:

1. Looks up credentials for the connection ID.
2. Takes a non-blocking per-network lock (if `flock` is available).
3. Checks connectivity via the checker URL.
4. If a captive portal is present, runs the login flow:
   - **Step 0** – Capture the portal redirect URL and parse its query parameters.
   - **Step 1** – Fetch the login page and discover the login-submit URL from its
     `<form action>`.
   - **Step 2** – Extract the `token` and session IDs from the page and cookie jar.
   - **Step 3** – POST the credentials.
   - **Step 4** – Perform the continue step (`POST_ACCESS_BANNER`).
   - **Step 5** – Send the DoCoA (Change of Authorization) request.
   - **Step 6** – Poll CheckCoAStatus. A `200` with a success body or a `400`
     (CoA already processed) are both treated as acceptable.
   - **Step 7** – Wait for access to be granted, retrying the connectivity check a
     few times.
   - **Step 8** – Confirm connectivity and report success or failure.

Endpoint URLs (`LoginSubmit`, `Continue`, `DoCoA`, `CheckCoAStatus`) are discovered
from the portal's responses where possible, falling back to the standard Cisco ISE
paths.

## Logs

All runtime files live under `/tmp`, which is a ramdisk on most systems — they do
not survive a reboot by design.

| Path | Contents |
| --- | --- |
| `/tmp/captive_portal_wifilog.txt` | Event and status log (one line per event/step). |
| `/tmp/captive_portal_response_log.txt` | Full HTTP responses (when enabled), size-capped. |
| `/tmp/captive_portal_cookies_<network>.txt` | Per-network curl cookie jar. |
| `/tmp/captive_portal_cookies_<network>.lock` | Per-network lock file (if `flock` is used). |

Files are created with `umask 077` because they contain session tokens.

## Testing

If the NetworkManager runtime/environment variables are not set, the script enters
testing mode: it fills in placeholder values and logs `***TESTING MODE ACTIVE***`.
This was primarily for early development purposes, but you can run it directly:

```sh
./04-CaptivePortal.sh
```

Check the log files listed above for the result.

## Troubleshooting

- **Nothing happens:** Confirm the script is executable, root-owned, and in
  `/etc/NetworkManager/dispatcher.d/`. Check `captive_portal_wifilog.txt` for the
  event.
- **"No stored credentials for network ...":** The `CONNECTION_ID` doesn't match any
  key in the config file. Matching is case-insensitive but must otherwise be exact.
- **Login fails at a specific step:** The response log contains the full HTML/JSON
  for each request, which is usually enough to see what the portal returned.
- **`grep -P` errors:** Install GNU grep; the parsing helpers require PCRE support.

## License

Zero-Clause BSD. See the license block at the top of `04-CaptivePortal.sh`.
