#!/usr/bin/bash

# Cisco ISE Captive Portal Login Script, V4.1
# Make executable, writable only by user, owned by root, and copy to /etc/NetworkManager/dispatcher.d/
#
# chmod u=rwx,og=rx ./04-CaptivePortal.sh
# sudo cp ./04-CaptivePortal.sh /etc/NetworkManager/dispatcher.d/
# sudo chown root:root /etc/NetworkManager/dispatcher.d/04-CaptivePortal.sh
#
# Credentials for one or more Wi-Fi networks belong in a separate config file
# (see "Multi-network configuration" below), not in this script. Its location
# is set via the CONFIG_FILE variable below (default shown here), e.g.:
#
#   sudo tee /etc/NetworkManager/captive-portal-networks.conf > /dev/null <<'EOF'
#   GUEST-NETWORK.username=guest1
#   GUEST-NETWORK.password=password123
#
#   Other-Guest-Wifi.username=someuser
#   Other-Guest-Wifi.password=somepass
#   EOF
#   sudo chown root:root /etc/NetworkManager/captive-portal-networks.conf
#   sudo chmod 600 /etc/NetworkManager/captive-portal-networks.conf
#
# Alternatively, you could change the default credentials below.

# https://networkmanager.dev/docs/api/latest/NetworkManager-dispatcher.html
# https://blogs.oracle.com/linux/post/networkmanager-dispatcher-scripts
#
# Requires GNU grep with PCRE support (grep -P) for the HTML/JSON parsing
# helpers below. This is standard on most Linux distros but not on
# busybox/macOS grep.

: <<license

Zero-Clause BSD
===============

Permission to use, copy, modify, and/or distribute this software for
any purpose with or without fee is hereby granted.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL
WARRANTIES WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES
OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE
FOR ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY
DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN
AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT
OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

license

# Variables
INTERFACE="$1"
EVENT="$2"

# Multi-network config file (override by exporting CAPTIVE_PORTAL_CONFIG env var
CONFIG_FILE="${CAPTIVE_PORTAL_CONFIG:-/etc/NetworkManager/captive-portal-networks.conf}"

# Default fallback credentials
NETWORK="GUEST-NETWORK"
USERNAME="guest1"
PASSWORD="password123"

CHECKER_URL="${CAPTIVE_PORTAL_CHECKER_URL:-http://networkcheck.kde.org/}"
USER_AGENT="NCSA Mosaic/3.0 (Windows 95)" # Tee hee (The captive portal doesn't seem to care)

# Base path for cookie and network lock files -- sanitized version of the network name added
# to end avoid collisions. (Probably an edge case. See sanitize_for_filename() below.)
COOKIE_FILE_BASE="/tmp/captive_portal_cookies"
LOG_FILE="/tmp/captive_portal_wifilog.txt"
RESPONSE_LOG="/tmp/captive_portal_response_log.txt"

# Log full request/response bodies to $RESPONSE_LOG. On by default; override
# with CAPTIVE_PORTAL_LOG_RESPONSES=0 to disable.
LOG_ALL_RESPONSES="${CAPTIVE_PORTAL_LOG_RESPONSES:-1}"

# Cap the response log size (bytes). /tmp is a tmpfs in my use case and at worst is
# probably purged within 10 days by systemd-tmpfiles in others. We don't need to keep
# history across reboots, so in the unlikely event the log grows past this cap we keep
# only the most recent portion rather than letting it grow without bound. Override with
# CAPTIVE_PORTAL_RESPONSE_LOG_MAX_BYTES.
RESPONSE_LOG_MAX_BYTES="${CAPTIVE_PORTAL_RESPONSE_LOG_MAX_BYTES:-1048576}"  # 1 MiB

# Restrict permissions on the files we create (logs, cookie jars, lock files).
# They contain session tokens, and /tmp is world-readable by default.
umask 077

TEST_UUID="deadc0de-cafe-f00d-babe-feedfacebeef"

# -------------------------------------------------------------------------------
# Logging Functions
#
# Use: log_message "LEVEL (Info, Warn, Error)" "MSG"
log_message() {
  local LEVEL="$1"
  local MSG="$2"
  # Format: YYYY-MM-DD HH:MM:SS [LEVEL] Message
  echo "$(date '+%Y-%m-%d %H:%M:%S') [$LEVEL] - $MSG" >> "$LOG_FILE"
}

# Use: log_response "TYPE" "$CONTENT"
log_response() {
  local TYPE="$1"
  local CONTENT="$2"
	if [ "$LOG_ALL_RESPONSES" -eq "1" ]; then
	  # Keep the response log bounded: /tmp is a ramdisk and we don't need to
	  # retain history, so once the file exceeds the cap, keep only the most
	  # recent portion (truncating mid-line is acceptable for a debug log).
	  if [ -f "$RESPONSE_LOG" ]; then
	    local size
	    size=$(wc -c < "$RESPONSE_LOG")
	    # Guard against a non-numeric override so the comparison can't error;
	    # if the cap isn't a plain integer, skip capping rather than fail.
	    if [[ "$RESPONSE_LOG_MAX_BYTES" =~ ^[0-9]+$ ]] && [ "$size" -gt "$RESPONSE_LOG_MAX_BYTES" ]; then
	      tail -c "$RESPONSE_LOG_MAX_BYTES" "$RESPONSE_LOG" > "$RESPONSE_LOG.tmp" && mv "$RESPONSE_LOG.tmp" "$RESPONSE_LOG"
	    fi
	  fi
	  {
	    echo "$(date '+%Y-%m-%d %H:%M:%S') *** $TYPE Response ***"
	    echo "$CONTENT"
	    echo "------------------------------"
	  } >> "$RESPONSE_LOG"
	fi
}

# Multi-network config
#
# The config file is plain key=value lines that populate the CAPTIVE_USERS and
# CAPTIVE_PASSWORDS associative arrays, both keyed by network name. The name is
# matched against the NetworkManager CONNECTION_ID for the connection, which for
# Wi-Fi is usually the SSID.
#
# Example config file contents:
#
#   GUEST-NETWORK.username=guest1
#   GUEST-NETWORK.password=password123
#
#   Other-Guest-Wifi.username=someuser
#   Other-Guest-Wifi.password=somepass

declare -A CAPTIVE_USERS=()
declare -A CAPTIVE_PASSWORDS=()

# Function to strip leading/trailing whitespace from a string
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Parse config file
if [[ -r "$CONFIG_FILE" ]]; then
  while IFS='=' read -r key value; do
    key="$(trim "$key")"
    [[ -z "$key" || "$key" =~ ^# ]] && continue
    value="$(trim "$value")"
    network="${key%.*}"
    field="${key##*.}"
    case "$field" in
      username) CAPTIVE_USERS["$network"]="$value" ;;
      password) CAPTIVE_PASSWORDS["$network"]="$value" ;;
      *) log_message "WARN" "Unrecognized config field '$field' for network '$network' in $CONFIG_FILE, ignoring" ;;
    esac
  done < "$CONFIG_FILE"

  # Drop any network missing a username or password with a warning
  for net in "${!CAPTIVE_USERS[@]}" "${!CAPTIVE_PASSWORDS[@]}"; do
    if [[ -z "${CAPTIVE_USERS[$net]:-}" || -z "${CAPTIVE_PASSWORDS[$net]:-}" ]]; then
      log_message "WARN" "Config entry for network '$net' is missing a username and/or password, ignoring"
      unset 'CAPTIVE_USERS[$net]' 'CAPTIVE_PASSWORDS[$net]'
    fi
  done
fi

# If the config file was missing/unreadable/empty use fallback
if [[ ${#CAPTIVE_USERS[@]} -eq 0 ]]; then
  CAPTIVE_USERS["$NETWORK"]="$USERNAME"
  CAPTIVE_PASSWORDS["$NETWORK"]="$PASSWORD"
  log_message "WARN" "No networks found in config file. Using defaults"
fi

# Function to replace anything that isn't alphanumeric/a dash/an underscore with
# an underscore, and make lowercase so a network name can be safely used as part
# of a filename for a per-network cookie/lock file.
sanitize_for_filename() {
  local s="${1,,}"
  s="${s//[^a-z0-9_-]/_}"
  printf '%s' "$s"
}

# Function to take a given a NetworkManager CONNECTION_ID, look for the matching key
# (network name) in CAPTIVE_USERS/CAPTIVE_PASSWORDS (case-insensitive) and
# return 0, or return 1 if there's no entry for that network.
find_network_credentials() {
  local id="$1" key
  for key in "${!CAPTIVE_USERS[@]}"; do
    if [[ "${key,,}" == "${id,,}" ]]; then
      printf '%s' "$key"
      return 0
    fi
  done
  return 1
}

# Resolve a possibly-relative URL string against the URL of the page it was
# found on, the way a browser resolves an action/href/URL string found in
# that page's HTML/JS. Three cases:
#   - absolute (http://... or https://...)          -> used as-is
#   - root-relative (starts with /)                  -> prefixed with $BASE_URL
#   - bare relative (anything else, e.g. "X.action")  -> resolved against the
#     directory of $current_url, NOT the site root. This distinction matters:
#     a real ISE deployment was observed using bare filenames like
#     'DoCoA.action' with no path prefix at all, and naively prefixing that
#     with $BASE_URL would silently produce the wrong URL
#     ("$BASE_URL/DoCoA.action" instead of ".../portal/DoCoA.action").
resolve_url() {
  local raw="$1" current_url="$2" dir
  if [[ "$raw" =~ ^https?:// ]]; then
    printf '%s' "$raw"
  elif [[ "$raw" == /* ]]; then
    printf '%s%s' "$BASE_URL" "$raw"
  else
    dir="${current_url%%\?*}"  # strip any query string
    dir="${dir%/*}"            # strip the last path segment
    printf '%s/%s' "$dir" "$raw"
  fi
}

# Given HTML and the URL it was fetched from, extract the target of the
# first <form ...> action="..." attribute, resolving it via resolve_url.
# Prints nothing (and returns 1) if no form/action is found -- the caller
# should keep whatever default it already has in that case. This is a
# reasonably reliable mechanism since a form's action attribute is a
# standard, always-present part of how a login/continue page tells the
# browser where to POST.
extract_form_action() {
  local html="$1" current_url="$2" action
  action=$(printf '%s' "$html" | grep -oP -m1 '<form\b[^>]*\baction="\K[^"]*')
  [ -z "$action" ] && return 1
  action="${action//&amp;/\&}"  # decode HTML-entity-encoded ampersands, if present
  resolve_url "$action" "$current_url"
}

# Helper function to extract token value from HTML/JSON
extract_token() {
  local html="$1"
  local token
  token=$(printf '%s' "$html" | grep -oP -m1 'name="token" value="\K[^"]+')
  if [ -n "$token" ]; then
    printf '%s' "$token"
    return 0
  else
    return 1
  fi
}

# Helper function to extract cookie values
extract_cookie_value() {
  local cookie_file="$1" pattern="$2"
  local value
  value=$(grep -oP -m1 "$pattern" "$cookie_file")
  if [ -n "$value" ]; then
    printf '%s' "$value"
    return 0
  else
    return 1
  fi
}

# Given HTML/JS, the URL it was fetched from, and a keyword, look for a
# quoted "...keyword....action" string containing that keyword anywhere in
# the text -- e.g. inside a fetch() call, an ajax() URL option, a JS object
# literal like `coaUrl: 'DoCoA.action'`, or similar -- and resolve it via
# resolve_url. Deliberately does NOT require a "/portal/" (or any other)
# path prefix on the matched string: real ISE traffic has been observed
# using bare relative filenames with no prefix at all (e.g. 'DoCoA.action'),
# so requiring one would silently never match. Prints nothing (and returns
# 1) if no match is found. This is still a much rougher heuristic than
# extract_form_action: the CoA steps are normally triggered by JavaScript
# rather than a plain HTML form, so there's no one standard place to find
# them, and this pattern is a best-effort net rather than a fully confirmed
# mechanism.
extract_quoted_action_path() {
  local html="$1" current_url="$2" keyword="$3" raw
  raw=$(printf '%s' "$html" | grep -ioP -m1 "['\"]\\K[^\"']*${keyword}[^\"']*\\.action(?=[\"'])")
  [ -z "$raw" ] && return 1
  resolve_url "$raw" "$current_url"
}

# Function to detect captive portal. http://networkcheck.kde.org/ should return "OK" in plain text.
# Returns 0 if no portal (connected), 1 if portal present or no connection
detect_portal() {
  DETECT_PAGE=$(curl -L -j -s --connect-timeout 10 --max-time 30 --fail-with-body "$CHECKER_URL")
  log_response "DETECTION" "$DETECT_PAGE"
  # The KDE network check returns exactly "OK" as plain text. A captive portal
  # will return HTML, so match on the exact trimmed response rather than a
  # substring (which could falsely match "OK" appearing in portal HTML).
  if [[ "$(trim "$DETECT_PAGE")" == "OK" ]]; then
    log_message "INFO" "Connection confirmed. No captive portal detected."
    return 0
  else
    log_message "INFO" "Captive portal present or no internet connection."
    return 1
  fi
}

# Function to attempt login to Cisco ISE portal
portal_login() {
  local curl_exit
  # Log attempt to login to the thing
  log_message "INFO" "Attempting login to $NETWORK captive portal."

  # Step 0: Get the captive portal
  # Send a request WITHOUT following redirects to capture the redirect URL

  # Send a request WITHOUT following redirects and ask curl for the resolved redirect target directly.
  # Empty output means the response wasn't a redirect & we (probably) already have network access.
  PORTAL_URL=$(curl -s -o /dev/null -w '%{redirect_url}' -c "$COOKIE_FILE" --connect-timeout 10 --max-time 30 "$CHECKER_URL")

  if [ -n "$PORTAL_URL" ]; then
    log_message "INFO" "Found portal URL: $PORTAL_URL"

    # Extract the hostname (without scheme or path)
    PORTAL_HOSTNAME=$(echo "$PORTAL_URL" | awk -F/ '{print $3}')

    # Strip a port number if present (e.g. "host:8443" -> "host") which isn't valid in a cookie-jar file,
    PORTAL_HOSTNAME="${PORTAL_HOSTNAME%%:*}"
    log_message "INFO" "Hostname: $PORTAL_HOSTNAME"

    # Extract the scheme and host (without trailing slash)
    BASE_URL=$(echo "$PORTAL_URL" | awk -F/ '{print $1 "//" $3}')

    # Remove trailing slash if still present for some reason (not sure why this became an issue)
    BASE_URL="${BASE_URL%/}"
    log_message "INFO" "Base URL: $BASE_URL"

    # Setup URL variables
    # Use the traditional Cisco ISE login path (/portal/PortalSetup.action) as the
    # login URL. The redirect URL (e.g. /portal/gateway) is a gateway/redirector
    # that doesn't serve the login page directly when accessed with query params.
    # We still extract and preserve the query string from the redirect for the
    # login page request.
    LOGIN_URL="$BASE_URL/portal/PortalSetup.action"
    POST_URL="$BASE_URL/portal/LoginSubmit.action?from=LOGIN"
    CONTINUE_URL="$BASE_URL/portal/Continue.action?from=POST_ACCESS_BANNER"
    DoCoA_URL="$BASE_URL/portal/DoCoA.action"
    CHECK_COA_URL="$BASE_URL/portal/CheckCoAStatus.action"

    # Extract query string
    query_string=$(echo "$PORTAL_URL" | grep -o '\?.*' | sed 's/^\?//')

    if [ -n "$query_string" ]; then
      declare -A params
      # Split into key=value pairs
      IFS='&' read -ra pairs <<< "$query_string"
      for pair in "${pairs[@]}"; do
        key=$(echo "$pair" | cut -d'=' -f1)
        value=$(echo "$pair" | cut -d'=' -f2-)
        params["$key"]="$value"
      done
      log_message "INFO" "===Extracted GET Parameters==="
      for k in "${!params[@]}"; do
        log_message "INFO" "$k = ${params[$k]}"
      done
      PORTAL_ID=${params["portal"]}
      sessionId=${params["sessionId"]}
      action=${params["action"]}
      redirect=${params["redirect"]}
    else
      log_message "ERROR" "Initial GET parameters not found."
      return 1
    fi
  else
      # No redirect means the checker returned its normal response -- the
      # network may have connected between the initial detection and now.
      if detect_portal; then
        log_message "INFO" "No redirect detected and connectivity confirmed; no login needed."
        return 0
      fi
      log_message "WARN" "Captive portal not found (no redirect detected)"
      return 1
  fi

	# Step 1: Get the login page
	# Reuse the exact query string captured from the redirect rather than
	# reconstructing one from a hardcoded subset of params. This was
	# previously just portal/sessionId/action/redirect, silently dropping
	# "token" -- harmless when LOGIN_URL was always the hardcoded
	# PortalSetup.action default (which apparently doesn't need it), but a
	# real run against a redirect resolving to /portal/gateway 404'd because
	# that endpoint DOES seem to require token. Forwarding the whole thing
	# verbatim is more robust either way, and shouldn't hurt PortalSetup.action
	# even if it doesn't need the extra param.
	LOGIN_PAGE_URL="$LOGIN_URL?$query_string"
	LOGIN_PAGE=$(curl -L -j -s -i -c "$COOKIE_FILE" --connect-timeout 10 --max-time 30 --fail-with-body "$LOGIN_PAGE_URL" -A "$USER_AGENT")

	# Log login page
	log_response "LOGIN PAGE" "$LOGIN_PAGE"

	# Discover the actual login-submit URL from the page's <form action>
	# rather than assuming the traditional path, falling back to the default
	# set above if extraction fails. Uses the pre-redirect request URL as the
	# resolution base (the request above follows redirects with -L, so if the
	# actual page ended up somewhere else after a further hop, this could be
	# slightly off for a bare relative action -- a reasonable approximation
	# rather than fully tracking curl's post-redirect URL).
	DISCOVERED_URL=$(extract_form_action "$LOGIN_PAGE" "$LOGIN_PAGE_URL")
	if [ -n "$DISCOVERED_URL" ]; then
	  log_message "INFO" "Discovered login submit URL from page: $DISCOVERED_URL"
	  POST_URL="$DISCOVERED_URL"
	else
	  log_message "INFO" "Could not discover login submit URL from page, using default: $POST_URL"
	fi

	# Step 2: Extract the token & SessionIds
	TOKEN=$(extract_token "$LOGIN_PAGE")
	# Not sure if this variable is ultimately different from $sessionId. The portal variables got a bit confusing.
	# APP_SESSION_ID isn't used in any request today, but we log it and keep it in
	# case Cisco starts requiring it in a future portal flow.
	APP_SESSION_ID=$(extract_cookie_value "$COOKIE_FILE" 'APPSESSIONID\t\K\w+')
	portalSessionId=$(extract_cookie_value "$COOKIE_FILE" 'portalSessionId\t\K[0-9a-zA-Z-]+')

	if [ -z "$TOKEN" ]; then
	  log_message "ERROR" "Token not obtained."
	  return 1
	fi

	# Log retrieved values
	log_message "INFO" "TOKEN=$TOKEN APPSESSIONID=$APP_SESSION_ID portalSessionId=$portalSessionId"

	# Manually write a cookie that javascript makes (I don't know any way to do that programatically).
	# Remove any existing entry first so repeated runs don't accumulate duplicates.
	if [ -f "$COOKIE_FILE" ]; then
	  grep -v 'checkCookiesEnabled' "$COOKIE_FILE" > "$COOKIE_FILE.tmp" || true
	  mv "$COOKIE_FILE.tmp" "$COOKIE_FILE"
	fi
	echo "#HttpOnly_$PORTAL_HOSTNAME	FALSE	/portal/	TRUE	0	checkCookiesEnabled	value" >> "$COOKIE_FILE"

	# Step 3: Perform the login
	LOGIN_RESPONSE=$(curl -s -i -b "$COOKIE_FILE" -c "$COOKIE_FILE" --connect-timeout 10 --max-time 30 --fail-with-body -X POST "$POST_URL" \
	  -H "User-Agent: $USER_AGENT" \
	  -H "Accept: text/html, */*; q=0.01" \
	  -H "Accept-Language: en-US,en;q=0.5" \
	  -H "Accept-Encoding: gzip, deflate, br, zstd" \
	  -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
	  -H "X-Requested-With: XMLHttpRequest" \
	  -H "Origin: $BASE_URL" \
	  -H "Connection: keep-alive" \
	  -H "Referer: $LOGIN_PAGE_URL" \
	  -H "Sec-Fetch-Dest: empty" \
	  -H "Sec-Fetch-Mode: cors" \
	  -H "Sec-Fetch-Site: same-origin" \
	  --data-urlencode "token=$TOKEN" \
	  --data-urlencode "portal=$PORTAL_ID" \
	  --data-urlencode "user.username=$USERNAME" \
	  --data-urlencode "token=$TOKEN" \
	  --data-urlencode "user.password=$PASSWORD")

	curl_exit=$?
	if [ $curl_exit -ne 0 ]; then
	  log_message "ERROR" "curl failed with exit code $curl_exit during login"
	  return 1
	fi

	# Log login response
	log_response "LOGIN ATTEMPT" "$LOGIN_RESPONSE"

	# Check for success message in the login response. The primary indicator is
	# the Cisco ISE success phrase; as a fallback, treat the presence of the
	# continue form/action as success too (more robust to wording changes).
	if grep -q 'very close to gaining network access' <<< "$LOGIN_RESPONSE" || grep -q 'Continue\.action' <<< "$LOGIN_RESPONSE"; then
	  log_message "INFO" "Login successful, need to continue"
	else
	  log_message "ERROR" "Login appears to have failed."
	  return 1
	fi

	# Discover the actual continue-step URL from the response, falling back
	# to the default set above if extraction fails.
	DISCOVERED_URL=$(extract_form_action "$LOGIN_RESPONSE" "$POST_URL")
	if [ -n "$DISCOVERED_URL" ]; then
	  log_message "INFO" "Discovered continue URL from response: $DISCOVERED_URL"
	  CONTINUE_URL="$DISCOVERED_URL"
	else
	  log_message "INFO" "Could not discover continue URL from response, using default: $CONTINUE_URL"
	fi

	# Make sure the token hasn't changed
	NEW_TOKEN=$(extract_token "$LOGIN_RESPONSE")
	if [ -n "$NEW_TOKEN" ]; then
	    TOKEN="$NEW_TOKEN"
	    unset NEW_TOKEN
	    log_message "INFO" "Token updated to: $TOKEN"
	else
	    log_message "WARN" "Could not extract new token, keeping existing: $TOKEN"
	fi

	# Step 4: Continue step (POST_ACCESS_BANNER)
	log_message "INFO" "Performing continue step for token=$TOKEN"
	CONTINUE_RESPONSE=$(curl -s -i -b "$COOKIE_FILE" -c "$COOKIE_FILE" --connect-timeout 10 --max-time 30 --fail-with-body -X POST "$CONTINUE_URL" \
	  -H "User-Agent: $USER_AGENT" \
	  -H 'Accept: text/html, */*; q=0.01' \
	  -H "Accept-Language: en-US,en;q=0.5" \
	  -H "Accept-Encoding: gzip, deflate, br, zstd" \
	  -H 'Content-Type: application/x-www-form-urlencoded; charset=UTF-8' \
	  -H 'X-Requested-With: XMLHttpRequest' \
	  -H "Origin: $BASE_URL" \
	  -H 'Sec-GPC: 1' \
	  -H "Connection: keep-alive" \
	  -H "Referer: $POST_URL" \
	  -H "Sec-Fetch-Dest: empty" \
	  -H "Sec-Fetch-Mode: cors" \
	  -H 'Sec-Fetch-Site: same-origin' \
	  -H 'Priority: u=0' \
	  --data-urlencode "token=$TOKEN")

	curl_exit=$?
	if [ $curl_exit -ne 0 ]; then
	  log_message "ERROR" "curl failed with exit code $curl_exit during continue step"
	  return 1
	fi

	log_response "CONTINUE" "$CONTINUE_RESPONSE"

	# Check if we reached the success page
	# Check for Cisco ISE success indicator, and also verify CoA URLs are present
	# (their presence means the portal is proceeding with the CoA flow)
	if grep -q 'You now have Internet access through this network' <<< "$CONTINUE_RESPONSE" || echo "$CONTINUE_RESPONSE" | grep -q 'DoCoA\|CheckCoA'; then
	  log_message "INFO" "Continue successful, now performing CoA"
	else
	  log_message "ERROR" "Continue step appears to have failed."
	  return 1
	fi

	# Attempt to discover the DoCoA/CheckCoAStatus URLs from the response
	# too. Unlike the form-based discovery above, these are normally
	# triggered by JavaScript rather than a plain HTML form, so this is a
	# rougher heuristic (a quoted "/portal/...CoA....action"-shaped string
	# anywhere in the response) rather than a validated mechanism -- it's a
	# defensive fallback net, not confirmed against a real deployment's
	# markup. Falls back to the defaults set above either way.
	#
	# log_response below already captures the full CONTINUE_RESPONSE, but on
	# a real deployment that page can be a large blob of mostly-unrelated
	# HTML/CSS, making it tedious to find the part that actually matters
	# here. So: pull out just the CoA-mentioning lines (grep on the literal
	# "CoA" capitalization Cisco uses, rather than a case-insensitive match,
	# to avoid noise from unrelated words like "coating") as its own log
	# entry -- a small, easy-to-review artifact for confirming whether this
	# heuristic actually holds against the real page, or refining it. If
	# "CoA" never appears at all, that's a strong signal the trigger lives in
	# an externally-loaded JS file rather than inline markup, which no amount
	# of regex tweaking here would fix -- flagging that explicitly too.
	COA_CONTEXT=$(echo "$CONTINUE_RESPONSE" | grep "CoA")
	if [ -n "$COA_CONTEXT" ]; then
	  log_response "CONTINUE (CoA-related lines only)" "$COA_CONTEXT"
	else
	  log_message "WARN" "No 'CoA' text found anywhere in the continue response -- DoCoA/CheckCoAStatus are likely triggered from a separate resource (e.g. an externally-loaded JS file) not visible in this HTML, meaning the discovery heuristic above has no chance of matching regardless of pattern."
	fi

	DISCOVERED_URL=$(extract_quoted_action_path "$CONTINUE_RESPONSE" "$CONTINUE_URL" "DoCoA")
	if [ -n "$DISCOVERED_URL" ]; then
	  log_message "INFO" "Discovered DoCoA URL from response: $DISCOVERED_URL"
	  DoCoA_URL="$DISCOVERED_URL"
	else
	  log_message "INFO" "Could not discover DoCoA URL from response, using default: $DoCoA_URL"
	fi

	DISCOVERED_URL=$(extract_quoted_action_path "$CONTINUE_RESPONSE" "$CONTINUE_URL" "CheckCoA")
	if [ -n "$DISCOVERED_URL" ]; then
	  log_message "INFO" "Discovered CheckCoAStatus URL from response: $DISCOVERED_URL"
	  CHECK_COA_URL="$DISCOVERED_URL"
	else
	  log_message "INFO" "Could not discover CheckCoAStatus URL from response, using default: $CHECK_COA_URL"
	fi

	# Check again to make sure the token hasn't changed
	NEW_TOKEN=$(extract_token "$CONTINUE_RESPONSE")
	if [ -n "$NEW_TOKEN" ]; then
	  TOKEN="$NEW_TOKEN"
	  unset NEW_TOKEN
	  log_message "INFO" "Token updated to: $TOKEN"
	else
	  log_message "WARN" "Could not extract new token, keeping existing: $TOKEN"
	fi

	# Validate the values the CoA steps depend on. Without a portalSessionId the
	# DoCoA/CheckCoAStatus requests would silently send an empty value.
	if [ -z "$portalSessionId" ]; then
	  log_message "ERROR" "portalSessionId not obtained; cannot perform CoA."
	  return 1
	fi
	if [ -z "$TOKEN" ]; then
	  log_message "ERROR" "Token not obtained; cannot perform CoA."
	  return 1
	fi

	# Step 5: DoCoA request
	sleep 2
	log_message "INFO" "Performing DoCoA request with portalSessionId=$portalSessionId and token=$TOKEN"
	COA_RESPONSE=$(curl -s -i -b "$COOKIE_FILE" -c "$COOKIE_FILE" --connect-timeout 10 --max-time 30 --fail-with-body -X POST "$DoCoA_URL" \
	  -H "User-Agent: $USER_AGENT" \
	  -H "Accept: */*" \
	  -H "Accept-Language: en-US,en;q=0.5" \
	  -H "Accept-Encoding: gzip, deflate, br, zstd" \
	  -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
	  -H "X-Requested-With: XMLHttpRequest" \
	  -H "Origin: $BASE_URL" \
	  -H 'Sec-GPC: 1' \
	  -H "Connection: keep-alive" \
	  -H "Referer: $CONTINUE_URL" \
	  -H "Sec-Fetch-Dest: empty" \
	  -H "Sec-Fetch-Mode: cors" \
	  -H "Sec-Fetch-Site: same-origin" \
	  --data-urlencode "delayToCoA=2" \
	  --data-urlencode "coaType=Reauth" \
	  --data-urlencode "coaSource=GUEST" \
	  --data-urlencode "coaReason=Guest authenticated for network access" \
	  --data-urlencode "waitForCoA=true" \
	  --data-urlencode "portalSessionId=$portalSessionId" \
	  --data-urlencode "token=$TOKEN")

	# With --fail-with-body, curl returns non-zero on HTTP >= 400. DoCoA should
	# return 200, so a non-zero exit here is worth flagging -- but we still fall
	# through to the status check / connectivity check rather than aborting.
	curl_exit=$?
	if [ $curl_exit -ne 0 ]; then
	  log_message "WARN" "curl returned exit code $curl_exit during DoCoA request, continuing to check status"
	fi

  log_response "CoA RESPONSE" "$COA_RESPONSE"

	# Check CoA response
	if echo "$COA_RESPONSE" | grep -q '"status":"success"'; then
      log_message "INFO" "DoCoA returned success"
	elif echo "$COA_RESPONSE" | grep -q '"status":"error"'; then
	    log_message "WARN" "DoCoA returned error, but continuing to check status"
	else
	    log_message "WARN" "DoCoA returned unexpected response, continuing to check status"
	fi

	# Step 6: Check CoA Status
	sleep 2
	log_message "INFO" "Checking CoA status for token=$TOKEN and portalSessionId=$portalSessionId"
	COA_STATUS_RESPONSE=$(curl -s -i -b "$COOKIE_FILE" -c "$COOKIE_FILE" --connect-timeout 10 --max-time 30 --fail-with-body -X POST "$CHECK_COA_URL" \
	 -H "User-Agent: $USER_AGENT" \
	 -H "Accept: */*" \
	 -H "Accept-Language: en-US,en;q=0.5" \
	 -H "Accept-Encoding: gzip, deflate, br, zstd" \
	 -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
	 -H "X-Requested-With: XMLHttpRequest" \
	 -H "Origin: $BASE_URL" \
	 -H 'Sec-GPC: 1' \
	 -H "Connection: keep-alive" \
	 -H "Referer: $CONTINUE_URL" \
	 -H "Sec-Fetch-Dest: empty" \
	 -H "Sec-Fetch-Mode: cors" \
	 -H "Sec-Fetch-Site: same-origin" \
	 --data-urlencode "token=$TOKEN" \
	 --data-urlencode "portalSessionId=$portalSessionId")

	# NOTE: do not treat a non-zero curl exit code as fatal here. With
	# --fail-with-body, curl returns 22 for HTTP 400, and HTTP 400 is an
	# expected/acceptable response from CheckCoAStatus (see the status check
	# below). The HTTP status line is parsed from the response instead.

  log_response "CoA STATUS" "$COA_STATUS_RESPONSE"

	# Check CoA status response
	# The CheckCoAStatus endpoint returns HTTP 200 with JSON when the CoA is
	# still pending, and HTTP 400 with an HTML error page when the CoA has
	# already been processed (no pending CoA to poll). Both are acceptable:
	# DoCoA already succeeded, so either way we can proceed to the connectivity check.
	COA_STATUS_HTTP=$(printf '%s' "$COA_STATUS_RESPONSE" | grep -m1 '^HTTP/' | awk '{print $2}')
	if [ -z "$COA_STATUS_HTTP" ]; then
	    log_message "WARN" "CoA status check returned no response, checking connectivity anyway"
	elif [[ "$COA_STATUS_HTTP" == "200" ]] && printf '%s' "$COA_STATUS_RESPONSE" | grep -q '"status":"success"'; then
	    log_message "INFO" "CoA status check returned success"
	elif [[ "$COA_STATUS_HTTP" == "400" ]]; then
	    log_message "INFO" "CoA status check returned HTTP 400 (CoA already processed), continuing"
	else
	    log_message "WARN" "CoA status check returned HTTP $COA_STATUS_HTTP, checking connectivity anyway"
	fi

	# Step 7: Wait for network access to be granted, retrying the connectivity
	# check a few times since CoA can take a variable amount of time to apply.
	log_message "INFO" "Waiting for network access to be granted..."
	local attempt max_attempts=5
	for (( attempt=1; attempt<=max_attempts; attempt++ )); do
	  sleep 5
	  if detect_portal; then
	    log_message "INFO" "Captive portal login success!"
	    return 0
	  fi
	  if [ "$attempt" -lt "$max_attempts" ]; then
	    log_message "INFO" "Network access not yet granted (attempt $attempt/$max_attempts), retrying..."
	  fi
	done

	log_message "ERROR" "No network connection. Captive portal login failed."
	return 1
}

# Function to check if we're connecting to a wifi network we have credentials for, and log all wifi network up/down events
do_the_thing() {
  case $EVENT in
	  up)
	    log_message "INFO" "Up: $INTERFACE - $CONNECTION_UUID - $CONNECTION_ID"
			# if up, we have credentials for this network, and we're not already trying to login,
			# then check for captive portal and attempt login if needed
			local matched_network lock_file lock_fd
			matched_network=$(find_network_credentials "$CONNECTION_ID")
			if [[ -n "$matched_network" ]]; then
			  NETWORK="$matched_network"
			  USERNAME="${CAPTIVE_USERS[$matched_network]}"
			  PASSWORD="${CAPTIVE_PASSWORDS[$matched_network]}"
			  COOKIE_FILE="${COOKIE_FILE_BASE}_$(sanitize_for_filename "$NETWORK").txt"

              # Avoid overlapping login attempts for the same network (e.g. if NetworkManager fires multiple "up"
			  # events in quick succession) by taking a non-blocking, per-network lock. The lock is released
			  # automatically when this backgrounded process exits. I'm not sure if flock is usually present by
			  # default so we check. I don't know that this is actually a potential problem.
			  lock_file="${COOKIE_FILE_BASE}_$(sanitize_for_filename "$NETWORK").lock"
			  if command -v flock &> /dev/null; then
			    exec {lock_fd}>"$lock_file"
			    if ! flock -n "$lock_fd"; then
			      log_message "WARN" "A login attempt for '$NETWORK' is already in progress, skipping."
			      return 0
			    fi
			  else
			    log_message "WARN" "flock not found, proceeding without a lock"
			  fi

			  log_message "INFO" "Recognized network '$NETWORK', checking connectivity."

				if detect_portal; then
				    return 0
				else
				    log_message "INFO" "Will attempt login..."
					portal_login
				fi

			else
			  log_message "INFO" "No stored credentials for network '$CONNECTION_ID', skipping."
			fi
			;;
		down)
			log_message "INFO" "Down: $INTERFACE - $CONNECTION_UUID - $CONNECTION_ID"
			return 0
			;;
		*)
			log_message "INFO" "$EVENT: $INTERFACE - $CONNECTION_UUID - $CONNECTION_ID"
			# I don't think we care about other possible Network Manager events on wifi, but here they are. (Maybe just dhcp4-change & dhcp6-change?)
			return 0;
			;;
	esac
}

# If runtime and environment variables are unset, then we're testing the script. This won't check the interface name so we can fake one manually.
TESTING_MODE=0
if [[ -z "$2" && -z "$CONNECTION_UUID" && -z "$CONNECTION_ID" && -z "$CONNECTIVITY_STATE" ]]; then
  TESTING_MODE=1
  # If environment or runtime variables are not set and we think we're testing, set them manually to expected values.
  : "${INTERFACE:=wtest}"
  : "${EVENT:=up}"
  # CONNECTION_UUID isn't matched against anywhere (do_the_thing matches on
  # CONNECTION_ID/network name), so this is just a placeholder value for
  # log messages to look realistic.
  : "${CONNECTION_UUID:=$TEST_UUID}"
  : "${CONNECTION_ID:=$NETWORK}"
  : "${CONNECTIVITY_STATE:=NOTSET}"
fi

# Check for and make notification of testing mode.
if [[ "$TESTING_MODE" -eq 1 ]]; then
  echo "Script testing mode is active. Check log files $LOG_FILE and $RESPONSE_LOG, and cookie files matching ${COOKIE_FILE_BASE}_*.txt."
  log_message "WARN" "***TESTING MODE ACTIVE***"
fi

# If this Network Manager event applies to a wireless network device (starts with w) then do the thing!
# Launches a a background process because NetworkManager times out in 3 seconds
if [[ $INTERFACE == w* ]]; then
  ( do_the_thing ) &
  BG_PID=$!
  log_message "INFO" "Started background process with PID $BG_PID"
fi
