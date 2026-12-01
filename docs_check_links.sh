#!/bin/bash
#
# docs_check_links.sh — fetch a documentation page, extract every link on it,
# and check each one, highlighting anything that is not HTTP 200.
#
# Usage:
#   ./docs_check_links.sh [URL] [options]
#   ./docs_check_links.sh --file page.html [URL] [options]
#
# Options:
#   --browser       Fetch the page with headless Chrome instead of curl. Good
#                   for JavaScript-rendered pages. Note that headless Chrome
#                   identifies itself as "HeadlessChrome" and some CDNs
#                   (docs.redhat.com) still refuse it -- use --chrome-app then.
#   --browser-path P  Path to the Chrome/Chromium binary (default: autodetect).
#   --real-chrome   Launch a normal (non-headless) Chrome with a throwaway
#                   profile and pull the rendered page over the DevTools
#                   protocol. Fully automatic, no manual save, and no Chrome
#                   settings to change. Opens a window for a few seconds.
#                   Needs node. This is the best option for docs.redhat.com.
#   --chrome-app    Fetch the page using your normal, visible Chrome via
#                   AppleScript (macOS). This is an ordinary page load in the
#                   browser you already use, so CDN bot filters let it through.
#                   Requires Chrome's "Allow JavaScript from Apple Events":
#                   View > Developer > Allow JavaScript from Apple Events.
#                   Opens a window briefly and closes it again.
#   --file PATH     Read the HTML from a local file instead of downloading it.
#                   Pass the original URL too so relative links still resolve.
#   --limit N       Only check the first N links (handy for a quick smoke test).
#   --timeout S     Per-link timeout in seconds (default 20).
#   --retry-delay S  Seconds to wait before re-testing a link that failed,
#                   to tell rate limiting apart from a genuinely dead link.
#                   Default 4; set 0 to disable the retry.
#   --host-delay S  Minimum seconds between requests to the same host, to
#                   avoid tripping rate limiters. Default 1; 0 disables.
#   --verify-blocked  After the main pass, re-check every 403/429 link in a
#                   real Chrome to get its true status. Turns "unverifiable"
#                   into a real answer. Needs node. Slower (~2s per link).
#   --strict-403    Count 403/429 responses as broken. By default they are
#                   reported separately in yellow, since they usually mean
#                   "bot-blocked", not "dead link".
#   --report DIR    Also write the results to files in DIR:
#                     ok.txt       links that returned 200
#                     broken.txt   links that are genuinely broken
#                     blocked.txt  links that could not be verified
#                     report.txt   the full run, formatted for reading
#                   The first three are tab-separated:
#                     <status>  <url>  <link text as shown on the page>
#                   The link text is what to search for in the page source.
#   --urls [FILE]   Check every URL listed in FILE, one per line. Lines that
#                   start with # are ignored, as are blank lines. Defaults to
#                   add_links_here.txt when no path is given. Each page gets
#                   its own results directory, named after its URL, under
#                   --report DIR (or ./results).
#   --only-bad      Print only links that are not 200.
#   --no-color      Disable colored output.
#
set -uo pipefail

DEFAULT_URL="https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html-single/deploy_models_using_distributed_inference_with_llm-d/index"
DEFAULT_URLS_FILE="add_links_here.txt"

URL=""
URLS_FILE=""
HTML_FILE=""
USE_BROWSER=0
USE_CHROME_APP=0
USE_REAL_CHROME=0
BROWSER_PATH=""
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIMIT=0          # 0 = no limit
TIMEOUT=20
RETRY_DELAY=4   # seconds to wait before re-testing a failing link
HOST_DELAY=1    # minimum seconds between requests to the same host
STRICT_403=0
VERIFY_BLOCKED=0
REPORT_DIR=""
ONLY_BAD=0
USE_COLOR="auto"
MAXLEN=110       # truncate very long URLs when printing redirect targets
UA="Mozilla/5.0 (compatible; docs-link-checker/1.0)"

while [ $# -gt 0 ]; do
    case "$1" in
        --browser)      USE_BROWSER=1; shift ;;
        --browser-path) BROWSER_PATH="$2"; USE_BROWSER=1; shift 2 ;;
        --real-chrome)  USE_REAL_CHROME=1; shift ;;
        --chrome-app)   USE_CHROME_APP=1; shift ;;
        --file)         HTML_FILE="$2"; shift 2 ;;
        --limit)        LIMIT="$2"; shift 2 ;;
        --timeout)      TIMEOUT="$2"; shift 2 ;;
        --retry-delay)  RETRY_DELAY="$2"; shift 2 ;;
        --host-delay)   HOST_DELAY="$2"; shift 2 ;;
        --verify-blocked) VERIFY_BLOCKED=1; shift ;;
        --strict-403)   STRICT_403=1; shift ;;
        --report)       REPORT_DIR="$2"; shift 2 ;;
        --urls)
            # value is optional; bare --urls means the default list file
            if [ $# -ge 2 ] && [ -n "${2:-}" ] && [ "${2#-}" = "$2" ]; then
                URLS_FILE="$2"; shift 2
            else
                URLS_FILE="$DEFAULT_URLS_FILE"; shift
            fi ;;
        --only-bad)     ONLY_BAD=1; shift ;;
        --no-color)     USE_COLOR="never"; shift ;;
        --color)        USE_COLOR="always"; shift ;;
        -h|--help)
            sed -n '2,40p' "$0" | sed -n '/^#/p' | sed 's/^# \{0,1\}//'
            exit 0 ;;
        -*)
            echo "Unknown option: $1" >&2; exit 2 ;;
        *)
            URL="$1"; shift ;;
    esac
done

[ -n "$URL" ] || URL="$DEFAULT_URL"

# ---------------------------------------------------------------- colors ----
if [ "$USE_COLOR" = "always" ] || { [ "$USE_COLOR" = "auto" ] && [ -t 1 ]; }; then
    RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'
    BLUE=$'\033[34m'; BOLD=$'\033[1m'; DIM=$'\033[2m'; RESET=$'\033[0m'
else
    RED=""; GREEN=""; YELLOW=""; BLUE=""; BOLD=""; DIM=""; RESET=""
fi

# ------------------------------------------------------------- url slug ----
# A filesystem-safe name built from the whole doc path, not just the last
# segment: "release_notes" is the tail of every product's release notes, so a
# last-segment name would collide across products.
url_slug() {
    local u="$1" host path slug
    slug=""

    host="$(printf '%s' "$u" | sed -e 's#^[a-zA-Z]*://##' -e 's#/.*$##' \
                                   -e 's/[?#].*$//')"
    path="$(printf '%s' "$u" | sed -e 's#^[a-zA-Z]*://[^/]*##' -e 's/[?#].*$//' \
                                   -e 's#/index$##' -e 's#/$##' -e 's#^/##')"

    if [ -n "$path" ]; then
        slug="$(printf '%s' "$path" \
                | tr '/' '\n' \
                | grep -vxE 'en|documentation|html-single|html' \
                | paste -sd_ - \
                | sed -e 's/[^A-Za-z0-9._-]/_/g' -e 's/__*/_/g' \
                      -e 's/^_*//' -e 's/_*$//')"
    fi

    # Root URLs, or paths made entirely of filler segments, fall back to host.
    [ -n "$slug" ] || \
        slug="$(printf '%s' "$host" | sed -e 's/[^A-Za-z0-9._-]/_/g')"

    printf '%s' "$slug"
}

# --------------------------------------------------------- batch driver ----
# With --urls, this script becomes a driver: it re-runs itself once per URL in
# the list, giving each its own results directory named after the URL.
if [ -n "$URLS_FILE" ]; then
    if [ ! -r "$URLS_FILE" ]; then
        printf '%sCannot read URL list: %s%s\n' "$RED" "$URLS_FILE" "$RESET" >&2
        printf 'Create it with one URL per line; lines starting with # are ignored.\n' >&2
        exit 1
    fi

    REPORT_BASE="${REPORT_DIR:-./results}"

    # Rebuild the child flags from parsed state rather than re-parsing argv.
    CHILD=()
    [ "$USE_BROWSER" -eq 1 ]     && CHILD+=(--browser)
    [ -n "$BROWSER_PATH" ]       && CHILD+=(--browser-path "$BROWSER_PATH")
    [ "$USE_REAL_CHROME" -eq 1 ] && CHILD+=(--real-chrome)
    [ "$USE_CHROME_APP" -eq 1 ]  && CHILD+=(--chrome-app)
    [ "$LIMIT" -gt 0 ]           && CHILD+=(--limit "$LIMIT")
    [ "$VERIFY_BLOCKED" -eq 1 ]  && CHILD+=(--verify-blocked)
    [ "$STRICT_403" -eq 1 ]      && CHILD+=(--strict-403)
    [ "$ONLY_BAD" -eq 1 ]        && CHILD+=(--only-bad)
    [ "$USE_COLOR" = "never" ]   && CHILD+=(--no-color)
    [ "$USE_COLOR" = "always" ]  && CHILD+=(--color)
    CHILD+=(--timeout "$TIMEOUT")
    CHILD+=(--retry-delay "$RETRY_DELAY")
    CHILD+=(--host-delay "$HOST_DELAY")

    # Count the URLs up front so progress can read "3 of 48". Counts only
    # lines that will actually be checked: comments, blanks and non-http
    # lines are excluded, matching the filtering in the loop below.
    N_URLS=$(sed -e 's/^[[:space:]]*//' "$URLS_FILE" \
             | grep -cE '^https?://' || true)
    [ -n "$N_URLS" ] || N_URLS=0

    printf '%s%s page(s) to check from %s%s\n' \
        "$BOLD" "$N_URLS" "$URLS_FILE" "$RESET"

    # Width of the largest index, for zero-padding the directory prefixes.
    IDX_WIDTH=${#N_URLS}
    [ "$IDX_WIDTH" -ge 1 ] || IDX_WIDTH=1

    n_total=0; n_failed=0; n_errored=0
    FAILED_PAGES=""
    RUN_DIRS=""

    # `|| [ -n "$line" ]` so a final line without a newline is still read
    while IFS= read -r line || [ -n "$line" ]; do
        line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        case "$line" in
            ''|'#'*) continue ;;             # blank or comment
        esac
        case "$line" in
            http://*|https://*) ;;
            *)  printf '%sSkipping (not an http/https URL): %s%s\n' \
                    "$YELLOW" "$line" "$RESET" >&2
                continue ;;
        esac

        n_total=$((n_total + 1))
        slug="$(url_slug "$line")"
        [ -n "$slug" ] || slug="page_$n_total"

        # Prefix with the position in the list so the directories line up
        # with the "[n of N]" progress. Zero-padded to the width of the
        # total, otherwise 10_ sorts before 2_ and the ordering is useless.
        slug="$(printf "%0${IDX_WIDTH}d" "$n_total")_$slug"

        printf '\n%s═══ [%s of %s] %s%s\n' \
            "$BOLD" "$n_total" "$N_URLS" "$line" "$RESET"
        printf '%s    results → %s/%s%s\n' "$DIM" "$REPORT_BASE" "$slug" "$RESET"

        # stdin from /dev/null so the child cannot swallow the URL list
        "$0" "$line" ${CHILD[@]+"${CHILD[@]}"} \
             --report "$REPORT_BASE/$slug" < /dev/null
        rc=$?

        RUN_DIRS="$RUN_DIRS$slug"$'\n'

        # A leftover marker means the child never wrote results, so whatever
        # is in that directory belongs to an earlier run.
        if [ -f "$REPORT_BASE/$slug/INCOMPLETE" ]; then
            n_errored=$((n_errored + 1))
            printf '%sThat page did not complete; its results directory is stale.%s\n' \
                "$RED" "$RESET" >&2
            FAILED_PAGES="$FAILED_PAGES$slug (INCOMPLETE - results are stale)"$'\n'
        elif [ "$rc" -eq 1 ]; then
            n_failed=$((n_failed + 1))
            FAILED_PAGES="$FAILED_PAGES$slug"$'\n'
        elif [ "$rc" -ne 0 ]; then
            n_errored=$((n_errored + 1))
            printf '%sThat page could not be checked (exit %s).%s\n' \
                "$RED" "$rc" "$RESET" >&2
            FAILED_PAGES="$FAILED_PAGES$slug (could not check)"$'\n'
        fi
    done < "$URLS_FILE"

    # ------------------------------- combined report of the broken links ----
    # One file gathering, for every page that has broken links, that page's
    # report header plus its broken section. Pages that came back clean are
    # left out: the point is a single thing to read and act on.
    FULL="$REPORT_BASE/full_report.txt"
    mkdir -p "$REPORT_BASE"
    n_with_broken=0

    {
        printf 'combined broken-link report\n'
        printf 'generated : %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'source    : %s\n' "$URLS_FILE"
        printf 'pages     : %s checked\n' "$n_total"
    } > "$FULL.tmp"

    printf '%s' "$RUN_DIRS" | while IFS= read -r d; do
        [ -n "$d" ] || continue
        [ -s "$REPORT_BASE/$d/broken.txt" ] || continue   # clean page, skip
        [ -f "$REPORT_BASE/$d/report.txt" ] || continue

        printf '\n\n═══ %s\n' "$d"

        # Page title directly under the directory name, so an entry can be
        # recognised by what the page is called, not just by its slug.
        ptitle="$(sed -n 's/^title   : //p' "$REPORT_BASE/$d/report.txt" | head -n 1)"
        [ -n "$ptitle" ] && printf '    %s\n' "$ptitle"

        # Header runs to the first blank line; then the broken section only,
        # stopping before the unverified/ok sections. The title is skipped
        # here because it has already been printed above.
        awk '
            BEGIN { inhdr = 1 }
            inhdr {
                if ($0 == "") { inhdr = 0 }
                else if ($0 !~ /^title   : /) { print }
                next
            }
            /^--- broken ---$/ { inbroken = 1; print ""; print; next }
            /^--- /            { inbroken = 0; next }
            inbroken           { print }
        ' "$REPORT_BASE/$d/report.txt"
    done >> "$FULL.tmp"

    # Count separately: the loop above runs in a subshell via the pipe.
    n_with_broken=$(printf '%s' "$RUN_DIRS" \
        | while IFS= read -r d; do
              [ -n "$d" ] && [ -s "$REPORT_BASE/$d/broken.txt" ] && echo x
          done | wc -l | tr -d ' ')

    if [ "${n_with_broken:-0}" -eq 0 ]; then
        printf '\n\nNo broken links found on any page.\n' >> "$FULL.tmp"
    fi
    mv "$FULL.tmp" "$FULL"

    printf '\n%s════════ batch summary ════════%s\n' "$BOLD" "$RESET"
    printf 'pages checked      : %s\n' "$n_total"
    printf '%spages with broken links: %s%s\n' "$RED" "$n_failed" "$RESET"
    [ "$n_errored" -gt 0 ] && \
        printf '%spages that failed to run: %s%s\n' "$RED" "$n_errored" "$RESET"
    printf 'results in         : %s\n' "$REPORT_BASE"
    if [ "${n_with_broken:-0}" -gt 0 ]; then
        printf '%scombined report    : %s  (%s page(s) with broken links)%s\n' \
            "$BOLD" "$FULL" "$n_with_broken" "$RESET"
    else
        printf 'combined report    : %s  (nothing broken)\n' "$FULL"
    fi

    if [ -n "$FAILED_PAGES" ]; then
        printf '\n%sNeeds attention:%s\n' "$RED$BOLD" "$RESET"
        printf '%s' "$FAILED_PAGES" | sed 's/^/  /'
        exit 1
    fi
    exit 0
fi

WORKDIR="$(mktemp -d)"

# Mark the results directory as untrustworthy for the duration of the run.
# Results are only written at the very end, so any early exit (failed fetch,
# Ctrl-C, a 403) would otherwise leave the PREVIOUS run's files sitting there
# looking current. write_report deletes this marker on success.
if [ -n "$REPORT_DIR" ]; then
    mkdir -p "$REPORT_DIR"
    {
        printf 'This run did not finish.\n\n'
        printf 'started : %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'page    : %s\n' "$URL"
        printf '\nAny ok.txt / broken.txt / blocked.txt / report.txt in this\n'
        printf 'directory is left over from an EARLIER run and may be stale.\n'
        printf 'Re-run the check; this file disappears when one completes.\n'
    } > "$REPORT_DIR/INCOMPLETE"
fi

# Always tear Chrome down, including on Ctrl-C or an early exit -- otherwise a
# headful Chrome with a throwaway profile is left running with no window to
# close it from. stop_chrome is defined further down; traps resolve at fire
# time, so the forward reference is fine.
CHROME_PID=""
CHROME_PORT=""
cleanup() {
    stop_chrome 2>/dev/null
    rm -rf "$WORKDIR"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# shorten a URL for display so one giant SSO redirect doesn't wreck the output
shorten() {
    local s="$1"
    if [ "${#s}" -gt "$MAXLEN" ]; then
        printf '%s…[%d chars]' "${s:0:$MAXLEN}" "${#s}"
    else
        printf '%s' "$s"
    fi
}

# ------------------------------------------------------ browser support ----
find_browser() {
    [ -n "$BROWSER_PATH" ] && { printf '%s' "$BROWSER_PATH"; return; }
    local c
    for c in \
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
        "/Applications/Chromium.app/Contents/MacOS/Chromium" \
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser" \
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" \
        "$(command -v google-chrome 2>/dev/null)" \
        "$(command -v chromium 2>/dev/null)" \
        "$(command -v chromium-browser 2>/dev/null)"
    do
        [ -n "$c" ] && [ -x "$c" ] && { printf '%s' "$c"; return; }
    done
    return 1
}

# Render a URL in headless Chrome and print the resulting DOM.
browser_fetch() {
    local target="$1" bin
    bin="$(find_browser)" || return 127
    "$bin" \
        --headless \
        --disable-gpu \
        --no-first-run \
        --no-default-browser-check \
        --user-data-dir="$WORKDIR/chrome-profile" \
        --virtual-time-budget=20000 \
        --dump-dom "$target" 2>/dev/null
}

# Launch a normal (non-headless) Chrome with a throwaway profile, pull the
# rendered DOM over the DevTools protocol, then shut it down again.
CHROME_SEQ=0

start_chrome() {
    local bin profile tries
    bin="$(find_browser)" || {
        printf 'No Chrome/Chromium found.\n' >&2; return 127; }
    command -v node >/dev/null 2>&1 || {
        printf 'node is required for this mode\n' >&2; return 127; }

    CHROME_SEQ=$((CHROME_SEQ + 1))
    profile="$WORKDIR/chrome-$CHROME_SEQ"
    mkdir -p "$profile"

    # port 0 => Chrome picks a free port and writes it to DevToolsActivePort
    "$bin" \
        --remote-debugging-port=0 \
        --user-data-dir="$profile" \
        --no-first-run \
        --no-default-browser-check \
        --disable-background-networking \
        --window-size=1280,900 \
        about:blank >/dev/null 2>&1 &
    CHROME_PID=$!

    tries=0
    while [ ! -s "$profile/DevToolsActivePort" ]; do
        tries=$((tries + 1))
        if [ "$tries" -gt 100 ]; then
            kill "$CHROME_PID" 2>/dev/null
            printf 'Chrome did not expose a DevTools port\n' >&2
            return 1
        fi
        sleep 0.2
    done
    CHROME_PORT="$(head -n 1 "$profile/DevToolsActivePort")"
}

stop_chrome() {
    [ -n "${CHROME_PID:-}" ] || return 0
    local i

    # SIGTERM lets Chrome shut its helper processes down itself; SIGKILL on
    # the parent would orphan the renderer and GPU processes.
    kill -TERM "$CHROME_PID" 2>/dev/null
    for i in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 "$CHROME_PID" 2>/dev/null || break
        sleep 0.3
    done

    # Still alive: take the children out first, then the parent.
    if kill -0 "$CHROME_PID" 2>/dev/null; then
        pkill -TERM -P "$CHROME_PID" 2>/dev/null
        sleep 0.5
        pkill -KILL -P "$CHROME_PID" 2>/dev/null
        kill -KILL "$CHROME_PID" 2>/dev/null
    fi

    wait "$CHROME_PID" 2>/dev/null
    CHROME_PID=""
    CHROME_PORT=""
}

real_chrome_fetch() {
    local target="$1" rc
    [ -f "$SCRIPT_DIR/cdp_fetch.js" ] || {
        printf 'missing helper: %s/cdp_fetch.js\n' "$SCRIPT_DIR" >&2; return 127; }
    start_chrome || return $?
    node "$SCRIPT_DIR/cdp_fetch.js" "$CHROME_PORT" "$target" 60000
    rc=$?
    stop_chrome
    return $rc
}

# Load the URL in the user's normal Chrome and return the rendered DOM.
# The URL is passed as an argv item, never interpolated into the script text.
chrome_app_fetch() {
    osascript - "$1" <<'APPLESCRIPT'
on run argv
    set theURL to item 1 of argv
    tell application "Google Chrome"
        if it is not running then
            launch
            delay 2
        end if
        set theWindow to make new window
        set theTab to active tab of theWindow
        set URL of theTab to theURL
        -- wait for the load to settle (up to ~60s)
        repeat with i from 1 to 120
            delay 0.5
            if loading of theTab is false then exit repeat
        end repeat
        delay 2
        set theSource to execute theTab javascript "document.documentElement.outerHTML"
        close theWindow
        return theSource
    end tell
end run
APPLESCRIPT
}

# ------------------------------------------- fetch the page (or load it) ----
if [ -n "$HTML_FILE" ]; then
    if [ ! -r "$HTML_FILE" ]; then
        printf '%sCannot read file: %s%s\n' "$RED" "$HTML_FILE" "$RESET" >&2
        exit 1
    fi
    cp "$HTML_FILE" "$WORKDIR/page.html"
    printf '%sReading%s %s\n' "$BOLD" "$RESET" "$HTML_FILE"
    printf '%sResolving relative links against%s %s\n' "$DIM" "$RESET" "$URL"
elif [ "$USE_REAL_CHROME" -eq 1 ]; then
    printf '%sFetching (real Chrome via DevTools)%s %s\n' "$BOLD" "$RESET" "$URL"
    printf '%sA Chrome window opens for a few seconds, then closes.%s\n' "$DIM" "$RESET"

    if ! real_chrome_fetch "$URL" > "$WORKDIR/page.html" 2> "$WORKDIR/cdp.err"; then
        printf '%sFetch via real Chrome failed:%s\n' "$RED" "$RESET" >&2
        cat "$WORKDIR/cdp.err" >&2
        exit 1
    fi

    if [ ! -s "$WORKDIR/page.html" ]; then
        printf '%sChrome returned an empty page.%s\n' "$RED" "$RESET" >&2
        exit 1
    fi
    if grep -qi '<title>Access Denied</title>' "$WORKDIR/page.html"; then
        printf '%sStill an Access Denied page.%s\n' "$RED" "$RESET" >&2
        exit 1
    fi

    # keep a copy next to the script so the page can be re-checked offline,
    # named after the URL so separate pages do not clobber each other
    SLUG="$(url_slug "$URL")"
    [ -n "$SLUG" ] || SLUG="page"
    SAVED="$SCRIPT_DIR/saved_${SLUG}.html"
    cp "$WORKDIR/page.html" "$SAVED"
    printf '%sSaved a copy to %s%s\n' "$DIM" "$SAVED" "$RESET"

elif [ "$USE_CHROME_APP" -eq 1 ]; then
    printf '%sFetching (your Chrome, via AppleScript)%s %s\n' "$BOLD" "$RESET" "$URL"
    printf '%sA Chrome window will open briefly and close again.%s\n' "$DIM" "$RESET"

    if ! chrome_app_fetch "$URL" > "$WORKDIR/page.html" 2> "$WORKDIR/osa.err"; then
        printf '%sAppleScript failed:%s\n' "$RED" "$RESET" >&2
        cat "$WORKDIR/osa.err" >&2
        if grep -qi 'JavaScript through AppleScript\|not allowed' "$WORKDIR/osa.err"; then
            printf '\n%sEnable: Chrome > View > Developer > Allow JavaScript from Apple Events\n' "$YELLOW" >&2
            printf 'You may also need to approve automation under\n' >&2
            printf 'System Settings > Privacy & Security > Automation.%s\n' "$RESET" >&2
        fi
        exit 1
    fi

    if [ ! -s "$WORKDIR/page.html" ]; then
        printf '%sChrome returned an empty page.%s\n' "$RED" "$RESET" >&2
        exit 1
    fi
    if grep -qi '<title>Access Denied</title>' "$WORKDIR/page.html"; then
        printf '%sStill an Access Denied page -- is the URL correct and viewable\n' "$RED" >&2
        printf 'when you open it in Chrome yourself?%s\n' "$RESET" >&2
        exit 1
    fi

elif [ "$USE_BROWSER" -eq 1 ]; then
    if ! BROWSER_BIN="$(find_browser)"; then
        printf '%sNo Chrome/Chromium found. Pass --browser-path /path/to/chrome.%s\n' \
            "$RED" "$RESET" >&2
        exit 1
    fi
    printf '%sFetching (headless browser)%s %s\n' "$BOLD" "$RESET" "$URL"
    printf '%susing %s%s\n' "$DIM" "$BROWSER_BIN" "$RESET"

    browser_fetch "$URL" > "$WORKDIR/page.html"

    if [ ! -s "$WORKDIR/page.html" ]; then
        printf '%sThe browser returned an empty page.%s\n' "$RED" "$RESET" >&2
        exit 1
    fi
    if grep -qi '<title>Access Denied</title>' "$WORKDIR/page.html"; then
        printf '%sThe site still returned an Access Denied page.%s\n' "$RED" "$RESET" >&2
        printf '%sSave the page from your normal browser and use --file instead.%s\n' \
            "$YELLOW" "$RESET" >&2
        exit 1
    fi
else
    printf '%sFetching%s %s\n' "$BOLD" "$RESET" "$URL"

    http_code=$(curl -sL --compressed --max-time 120 -A "$UA" \
                     -w '%{http_code}' "$URL" -o "$WORKDIR/page.html")

    if [ "$http_code" != "200" ]; then
        printf '%sFailed to download the page (HTTP %s).%s\n' \
            "$RED" "$http_code" "$RESET" >&2
        if [ "$http_code" = "403" ] || [ "$http_code" = "429" ]; then
            printf '%sThis site refuses plain HTTP clients. Retry with a real browser:\n' "$YELLOW" >&2
            printf '  %s --browser "%s"\n' "$0" "$URL" >&2
            printf 'or save the page from your browser and use:\n' >&2
            printf '  %s --file saved.html "%s"%s\n' "$0" "$URL" "$RESET" >&2
        fi
        exit 1
    fi
fi

PAGE_BYTES=$(wc -c < "$WORKDIR/page.html" | tr -d ' ')
printf '%sLoaded %s bytes%s\n\n' "$DIM" "$PAGE_BYTES" "$RESET"

# ------------------------------------------------- base URL for resolving ----
# scheme://host  and  the directory the page lives in
BASE_NOFRAG="${URL%%#*}"
BASE_NOQUERY="${BASE_NOFRAG%%\?*}"
SCHEME="${URL%%://*}"
REST="${URL#*://}"
HOST="${REST%%/*}"
ORIGIN="$SCHEME://$HOST"
BASE_DIR="${BASE_NOQUERY%/*}"

# ------------------------------------------------- extract <a href> + text ----
# Splitting on '<' puts each tag at the start of a line, and everything after
# that tag's '>' is the link text. Keeping the text lets a broken link be
# found in the page by what it says, which is far easier than hunting a URL.
# Strip HTML comments first. Markup inside <!-- --> is never rendered, so any
# href in there is not a link on the page. Red Hat's pages carry an IE 8
# conditional comment containing a dead announcement link, which otherwise
# gets reported as broken on every single page.
if command -v perl >/dev/null 2>&1; then
    perl -0777 -pe 's/<!--.*?-->//gs' "$WORKDIR/page.html" \
        > "$WORKDIR/page.clean.html"
else
    # No perl: fall back to the raw page rather than failing outright.
    cp "$WORKDIR/page.html" "$WORKDIR/page.clean.html"
    printf '%sperl not found; links inside HTML comments may be reported.%s\n' \
        "$YELLOW" "$RESET" >&2
fi

# ------------------------------------------------------------ page title ----
# Recorded in the report so a results directory, and the combined report,
# can be identified by what the page is called rather than by its slug.
PAGE_TITLE="$(tr '\n\r\t' '   ' < "$WORKDIR/page.clean.html" \
    | grep -oiE '<title[^>]*>[^<]*</title>' | head -n 1 \
    | sed -E 's#<[^>]*>##g' \
    | sed -e 's/&amp;/\&/g' -e 's/&nbsp;/ /g' -e 's/&lt;/</g' -e 's/&gt;/>/g' \
          -e 's/&quot;/"/g' -e 's/&#39;/'"'"'/g' -e 's/&#[0-9]*;/ /g' \
    | sed -e 's/[[:space:]][[:space:]]*/ /g' -e 's/^ //' -e 's/ $//')"

tr '<' '\n' < "$WORKDIR/page.clean.html" \
    | grep -iE '^a[[:space:]]' \
    > "$WORKDIR/anchor_tags.txt"

while IFS= read -r tag; do
    href="$(printf '%s' "$tag" \
            | grep -oiE "href=(\"[^\"]*\"|'[^']*')" | head -n 1 \
            | sed -E "s/^[hH][rR][eE][fF]=.//; s/.\$//")"
    [ -n "$href" ] || continue
    href="$(printf '%s' "$href" | sed -e 's/&amp;/\&/g' -e 's/&#38;/\&/g')"

    # text runs from the tag's '>' to the next '<' (already the line end)
    text=""
    case "$tag" in *'>'*) text="${tag#*>}" ;; esac
    text="$(printf '%s' "$text" \
            | sed -e 's/&amp;/\&/g' -e 's/&nbsp;/ /g' -e 's/&lt;/</g' \
                  -e 's/&gt;/>/g' -e 's/&quot;/"/g' -e 's/&#39;/'"'"'/g' \
                  -e 's/&#[0-9]*;/ /g' \
                  -e 's/[[:space:]][[:space:]]*/ /g' \
                  -e 's/^ //' -e 's/ $//')"

    printf '%s\t%s\n' "$href" "$text"
done < "$WORKDIR/anchor_tags.txt" > "$WORKDIR/raw_pairs.tsv"

RAW_COUNT=$(wc -l < "$WORKDIR/raw_pairs.tsv" | tr -d ' ')

# ------------------------------------------- normalise / filter / dedupe ----
while IFS="$(printf '\t')" read -r link text; do
    # trim whitespace
    link="$(printf '%s' "$link" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [ -n "$link" ] || continue

    case "$link" in
        '#'*|'')                            continue ;;  # in-page anchor
        mailto:*|javascript:*|tel:*|data:*) continue ;;  # not fetchable
        http://*|https://*)                 ;;           # absolute, keep
        //*)                                link="$SCHEME:$link" ;;
        /*)                                 link="$ORIGIN$link" ;;
        *)                                  link="$BASE_DIR/$link" ;;
    esac

    # drop the fragment — it never changes the HTTP response
    link="${link%%#*}"
    [ -n "$link" ] || continue

    printf '%s\t%s\n' "$link" "$text"
done < "$WORKDIR/raw_pairs.tsv" \
    | awk -F'\t' '!seen[$1]++' > "$WORKDIR/pairs.tsv"

cut -f1 "$WORKDIR/pairs.tsv" > "$WORKDIR/links.txt"

# anchor text for a URL, empty if the link had none (e.g. an image link)
link_text() {
    awk -F'\t' -v u="$1" '$1 == u { print $2; exit }' "$WORKDIR/pairs.tsv"
}

TOTAL=$(wc -l < "$WORKDIR/links.txt" | tr -d ' ')

if [ "$LIMIT" -gt 0 ] && [ "$TOTAL" -gt "$LIMIT" ]; then
    head -n "$LIMIT" "$WORKDIR/links.txt" > "$WORKDIR/links.limited.txt"
    mv "$WORKDIR/links.limited.txt" "$WORKDIR/links.txt"
    TOTAL="$LIMIT"
    printf '%sLimited to the first %s links.%s\n' "$YELLOW" "$LIMIT" "$RESET"
fi

printf '%sFound %s href values → %s unique checkable links%s\n\n' \
    "$BOLD" "$RAW_COUNT" "$TOTAL" "$RESET"

if [ "$TOTAL" -eq 0 ]; then
    # Do not exit here: fall through so the summary and the report files are
    # still produced. Every loop below is a no-op on an empty link list, and
    # a batch run needs evidence for this page rather than silence.
    printf '%sNo links found on the page.%s\n' "$YELLOW" "$RESET"
    printf '%sIf that is unexpected, the fetch likely returned an error page\n' "$DIM"
    printf 'instead of the document; try --real-chrome.%s\n' "$RESET"
fi

# ------------------------------------------------------- per-host pacing ----
# Space out consecutive requests to the same host. Hosts throttle per client,
# and a page's links are usually clustered on a few hosts, so back-to-back
# requests are what trips the limiter. github.com is the worst offender: once
# throttled it answers 404, which is indistinguishable from a dead page.
host_pace() {
    local h="$1" now last wait f
    [ "${HOST_DELAY:-0}" -gt 0 ] || return 0
    f="$WORKDIR/hostts_$(printf '%s' "$h" | tr -c 'A-Za-z0-9._-' '_')"
    now=$(date +%s)
    if [ -f "$f" ]; then
        last=$(cat "$f" 2>/dev/null)
        [ -n "$last" ] || last=0
        wait=$(( HOST_DELAY - (now - last) ))
        if [ "$wait" -gt 0 ]; then
            sleep "$wait"
            now=$(date +%s)
        fi
    fi
    printf '%s' "$now" > "$f"
}

# ----------------------------------------------------------- check a URL ----
# Prints "<code> <final-url>"; HEAD first, GET fallback when HEAD is refused.
check_url() {
    local u="$1" out code

    out=$(curl -s -o /dev/null -I -L --max-time "$TIMEOUT" -A "$UA" \
              -w '%{http_code} %{url_effective}' "$u" 2>/dev/null)
    code="${out%% *}"

    # Plenty of servers mishandle HEAD (redhat.com returns 404 to HEAD but 200
    # to GET). Never report a failure without confirming it with a real GET.
    if [ "$code" != "200" ]; then
        out=$(curl -s -o /dev/null -L --max-time "$TIMEOUT" -A "$UA" \
                  -w '%{http_code} %{url_effective}' "$u" 2>/dev/null)
        code="${out%% *}"
    fi

    # Still not 200: pause and try once more. Rate limiting is the single
    # biggest source of false positives here, and github.com in particular
    # answers a throttled request with 404 rather than 429 or 503 -- which
    # makes a throttled link look exactly like a dead one. A link is only
    # called broken if it fails twice with a gap in between.
    if [ "$code" != "200" ] && [ "${RETRY_DELAY:-0}" -gt 0 ]; then
        sleep "$RETRY_DELAY"
        out=$(curl -s -o /dev/null -L --max-time "$TIMEOUT" -A "$UA" \
                  -w '%{http_code} %{url_effective}' "$u" 2>/dev/null)
    fi

    printf '%s' "$out"
}

# ------------------------------------------------------------- main loop ----
ok=0; bad=0; blocked=0; n=0
: > "$WORKDIR/failures.txt"
: > "$WORKDIR/blocked.txt"
: > "$WORKDIR/oks.txt"

while IFS= read -r link; do
    n=$((n + 1))

    lhost="${link#*://}"; lhost="${lhost%%/*}"
    host_pace "$lhost"

    result="$(check_url "$link")"
    code="${result%% *}"
    final="${result#* }"
    [ "$code" = "$result" ] && final=""

    interesting=1
    if [ "$code" = "200" ]; then
        ok=$((ok + 1)); color="$GREEN"; interesting=0
        printf '200\t%s\t%s\n' "$link" "$(link_text "$link")" >> "$WORKDIR/oks.txt"
    elif { [ "$code" = "403" ] || [ "$code" = "429" ]; } && [ "$STRICT_403" -eq 0 ]; then
        # Almost always CDN bot protection rather than a dead link.
        blocked=$((blocked + 1)); color="$YELLOW"
        printf '%s\t%s\t%s\n' "$code" "$link" "$(link_text "$link")" \
            >> "$WORKDIR/blocked.txt"
    else
        bad=$((bad + 1)); color="$RED"
        printf '%s\t%s\t%s\n' "$code" "$link" "$(link_text "$link")" \
            >> "$WORKDIR/failures.txt"
    fi

    [ "$code" = "000" ] && code="ERR"

    if [ "$ONLY_BAD" -eq 0 ] || [ "$interesting" -eq 1 ]; then
        printf '%s[%*d/%d]%s %s%-4s%s %s\n' \
            "$DIM" "${#TOTAL}" "$n" "$TOTAL" "$RESET" \
            "$color$BOLD" "$code" "$RESET" "$link"

        # show where it ended up, if a redirect moved it
        if [ -n "$final" ] && [ "$final" != "$link" ]; then
            printf '%s      ↳ %s%s\n' "$DIM" "$(shorten "$final")" "$RESET"
        fi
    fi
done < "$WORKDIR/links.txt"

# --------------------------------------------------------------- summary ----
# ------------------------------- re-check blocked links in a real Chrome ----
if [ "$VERIFY_BLOCKED" -eq 1 ] && [ "$blocked" -gt 0 ]; then
    if [ ! -f "$SCRIPT_DIR/cdp_check.js" ]; then
        printf '\n%smissing helper: %s/cdp_check.js%s\n' \
            "$RED" "$SCRIPT_DIR" "$RESET" >&2
    else
        printf '\n%sRe-checking %s blocked link(s) in a real Chrome...%s\n' \
            "$BOLD" "$blocked" "$RESET"

        cut -f2 < "$WORKDIR/blocked.txt" > "$WORKDIR/blocked_urls.txt"

        if start_chrome; then
            # Run the helper under a watchdog. Its own waits are bounded, but
            # a wedged Chrome must never be able to hang the whole script.
            # stderr is left attached so progress is visible as it goes.
            node "$SCRIPT_DIR/cdp_check.js" "$CHROME_PORT" \
                 "$WORKDIR/blocked_urls.txt" > "$WORKDIR/verified.txt" &
            node_pid=$!

            budget=$(( blocked * 40 + 120 ))
            waited=0
            while kill -0 "$node_pid" 2>/dev/null; do
                sleep 2
                waited=$((waited + 2))
                if [ "$waited" -ge "$budget" ]; then
                    printf '%sVerify pass exceeded %ss; stopping it.%s\n' \
                        "$YELLOW" "$budget" "$RESET" >&2
                    kill -TERM "$node_pid" 2>/dev/null
                    sleep 2
                    kill -KILL "$node_pid" 2>/dev/null
                    break
                fi
            done
            wait "$node_pid" 2>/dev/null
            verify_rc=$?
            stop_chrome
        else
            verify_rc=1
        fi

        # Use whatever it managed to produce. A partial result is still worth
        # folding in; links it never reached are recovered further down.
        if [ -s "$WORKDIR/verified.txt" ]; then
            # fold the verified results back into the counters
            blocked=0
            : > "$WORKDIR/blocked.txt"
            while IFS=' ' read -r vcode vurl; do
                [ -n "$vurl" ] || continue

                # A Chrome navigation timeout is not evidence of a dead link.
                # Confirm with curl: only a hard connection failure (000)
                # counts as broken; anything else stays unverified.
                if [ "$vcode" = "ERR" ]; then
                    ccode=$(curl -s -o /dev/null -L --max-time "$TIMEOUT" \
                                 -A "$UA" -w '%{http_code}' "$vurl" 2>/dev/null)
                    if [ "$ccode" != "000" ] && [ "$ccode" != "403" ] \
                       && [ "$ccode" != "429" ] && [ -n "$ccode" ]; then
                        vcode="$ccode"
                    elif [ "$ccode" != "000" ]; then
                        vcode="SKIP"   # still bot-blocked; genuinely unknown
                    fi
                fi

                vtext="$(link_text "$vurl")"

                if [ "$vcode" = "SKIP" ]; then
                    blocked=$((blocked + 1))
                    printf 'n/a\t%s\t%s\n' "$vurl" "$vtext" >> "$WORKDIR/blocked.txt"
                    printf '  %sn/a %s %s\n' "$YELLOW" "$RESET" "$vurl"
                elif [ "$vcode" = "200" ]; then
                    ok=$((ok + 1))
                    printf '200\t%s\t%s\n' "$vurl" "$vtext" >> "$WORKDIR/oks.txt"
                    [ "$ONLY_BAD" -eq 0 ] && \
                        printf '  %s%-4s%s %s\n' "$GREEN" "$vcode" "$RESET" "$vurl"
                elif [ "$vcode" = "403" ] || [ "$vcode" = "429" ]; then
                    blocked=$((blocked + 1))
                    printf '%s\t%s\t%s\n' "$vcode" "$vurl" "$vtext" \
                        >> "$WORKDIR/blocked.txt"
                    printf '  %s%-4s%s %s\n' "$YELLOW" "$vcode" "$RESET" "$vurl"
                else
                    bad=$((bad + 1))
                    printf '%s\t%s\t%s\n' "$vcode" "$vurl" "$vtext" \
                        >> "$WORKDIR/failures.txt"
                    printf '  %s%-4s%s %s\n' "$RED" "$vcode" "$RESET" "$vurl"
                    [ -n "$vtext" ] && \
                        printf '       %s↳ link text: "%s"%s\n' "$DIM" "$vtext" "$RESET"
                fi
            done < "$WORKDIR/verified.txt"

            # If the verify pass died early (Chrome killed, Ctrl-C), every
            # link it never reached must stay counted as blocked rather than
            # silently disappearing from the totals.
            cut -d' ' -f2- < "$WORKDIR/verified.txt" | sort -u \
                > "$WORKDIR/verified_urls.txt"
            missing=0
            while IFS= read -r murl; do
                [ -n "$murl" ] || continue
                if ! grep -qxF "$murl" "$WORKDIR/verified_urls.txt"; then
                    blocked=$((blocked + 1))
                    missing=$((missing + 1))
                    printf 'n/a\t%s\t%s\n' "$murl" "$(link_text "$murl")" \
                        >> "$WORKDIR/blocked.txt"
                fi
            done < "$WORKDIR/blocked_urls.txt"
            if [ "$missing" -gt 0 ]; then
                printf '%sVerify pass ended early; %s link(s) left unverified.%s\n' \
                    "$YELLOW" "$missing" "$RESET"
            fi
        else
            printf '%sCould not verify blocked links in Chrome.%s\n' \
                "$YELLOW" "$RESET" >&2
        fi
    fi
fi

printf '\n%s──────── summary ────────%s\n' "$BOLD" "$RESET"
printf 'checked : %s\n' "$TOTAL"
printf '%sOK (200): %s%s\n' "$GREEN" "$ok" "$RESET"
[ "$blocked" -gt 0 ] && printf '%sblocked : %s  (403/429 — bot protection, not necessarily broken)%s\n' \
    "$YELLOW" "$blocked" "$RESET"
printf '%sbroken  : %s%s\n' "$RED" "$bad" "$RESET"

if [ "$blocked" -gt 0 ]; then
    printf '\n%sBlocked by bot protection — verify these in a browser:%s\n' "$YELLOW$BOLD" "$RESET"
    while IFS="$(printf '\t')" read -r code link text; do
        printf '  %s%-4s%s %s\n' "$YELLOW" "$code" "$RESET" "$link"
        [ -n "$text" ] && printf '       %s↳ "%s"%s\n' "$DIM" "$text" "$RESET"
    done < "$WORKDIR/blocked.txt"
fi

write_report() {
    [ -n "$REPORT_DIR" ] || return 0
    mkdir -p "$REPORT_DIR"

    # The per-link files may not exist yet if the run stopped early (no links
    # found, for instance). Always produce the full set, even if empty, so a
    # batch run never leaves a page with no evidence at all.
    for pair in "oks.txt:ok.txt" "failures.txt:broken.txt" \
                "blocked.txt:blocked.txt"; do
        src="$WORKDIR/${pair%%:*}"
        dst="$REPORT_DIR/${pair##*:}"
        if [ -f "$src" ]; then cp "$src" "$dst"; else : > "$dst"; fi
    done

    {
        printf 'link check — %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
        printf 'page    : %s\n' "$URL"
        [ -n "${PAGE_TITLE:-}" ] && printf 'title   : %s\n' "$PAGE_TITLE"
        printf 'checked : %s\n' "${TOTAL:-0}"
        printf 'ok      : %s\n' "${ok:-0}"
        printf 'blocked : %s\n' "${blocked:-0}"
        printf 'broken  : %s\n' "${bad:-0}"
        if [ "${TOTAL:-0}" -eq 0 ]; then
            printf '\nNo checkable links were found on this page.\n'
            printf 'If that is unexpected, the fetch probably returned an\n'
            printf 'error page rather than the document — try --real-chrome.\n'
        fi
        if [ -s "$WORKDIR/failures.txt" ]; then
            printf '\n--- broken ---\n'
            awk -F'\t' '{
                printf "%-4s %s\n", $1, $2
                if ($3 != "") printf "     linked from the text: \"%s\"\n", $3
            }' "$WORKDIR/failures.txt"
        fi
        if [ -s "$WORKDIR/blocked.txt" ]; then
            printf '\n--- unverified ---\n'
            awk -F'\t' '{
                printf "%-4s %s\n", $1, $2
                if ($3 != "") printf "     \"%s\"\n", $3
            }' "$WORKDIR/blocked.txt"
        fi
        if [ -s "$WORKDIR/oks.txt" ]; then
            printf '\n--- ok ---\n'
            awk -F'\t' '{ printf "%-4s %s\n", $1, $2 }' "$WORKDIR/oks.txt"
        fi
    } > "$REPORT_DIR/report.txt"

    # The run reached the end, so the files above are current.
    rm -f "$REPORT_DIR/INCOMPLETE"

    printf '\n%sWrote ok.txt, broken.txt, blocked.txt, report.txt to %s%s\n' \
        "$DIM" "$REPORT_DIR" "$RESET"
}

write_report

if [ "$bad" -gt 0 ]; then
    printf '\n%sLinks that did not return 200:%s\n' "$RED$BOLD" "$RESET"
    while IFS="$(printf '\t')" read -r code link text; do
        [ "$code" = "000" ] && code="ERR"
        printf '  %s%-4s%s %s\n' "$RED" "$code" "$RESET" "$link"
        [ -n "$text" ] && \
            printf '       %s↳ linked from the text: "%s"%s\n' "$DIM" "$text" "$RESET"
    done < "$WORKDIR/failures.txt"
    exit 1
fi

exit 0
