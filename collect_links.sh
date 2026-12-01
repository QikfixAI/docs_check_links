#!/bin/bash
#
# collect_links.sh — fetch a documentation landing page and print every
# documentation page it links to, one URL per line, ready to append to
# add_links_here.txt.
#
# Usage:
#   ./collect_links.sh <URL> [options]
#   ./collect_links.sh <URL> >> add_links_here.txt
#
# Options:
#   --real-chrome   Fetch with a real, non-headless Chrome via the DevTools
#                   protocol (default). Required for docs.redhat.com, which
#                   returns 403 to plain HTTP clients.
#   --curl          Fetch with curl instead. Faster, but blocked by CDN bot
#                   filters on some sites.
#   --file PATH     Read the HTML from a local file instead of fetching.
#                   Pass the original URL too so relative links resolve.
#   --same-host     Keep every link on the same host, not just doc pages.
#   --all           Keep every http/https link, with no filtering at all.
#   --as-is         Keep guide URLs exactly as the page wrote them. By
#                   default /html/<guide> is rewritten to the single-page
#                   form /html-single/<guide>/index, which is what the link
#                   checker wants: one request covers the whole guide.
#   --with-text     Precede each URL with a comment giving its link text.
#   --no-header     Omit the leading "# collected from ..." comment block.
#   --help          Show this help.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

URL=""
HTML_FILE=""
FETCH="real-chrome"
SCOPE="docs"      # docs | same-host | all
HTML_SINGLE=1
WITH_TEXT=0
HEADER=1

while [ $# -gt 0 ]; do
    case "$1" in
        --real-chrome) FETCH="real-chrome"; shift ;;
        --curl)        FETCH="curl"; shift ;;
        --file)        HTML_FILE="$2"; FETCH="file"; shift 2 ;;
        --same-host)   SCOPE="same-host"; shift ;;
        --all)         SCOPE="all"; shift ;;
        --as-is)       HTML_SINGLE=0; shift ;;
        --with-text)   WITH_TEXT=1; shift ;;
        --no-header)   HEADER=0; shift ;;
        -h|--help)
            sed -n '2,32p' "$0" | sed -n '/^#/p' | sed 's/^# \{0,1\}//'
            exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 2 ;;
        *)  URL="$1"; shift ;;
    esac
done

if [ -z "$URL" ]; then
    echo "Usage: $0 <URL> [options]   (see --help)" >&2
    exit 2
fi

# Everything the script says about itself goes to stderr, so stdout stays a
# clean list that can be redirected straight into a file.
log() { printf '%s\n' "$*" >&2; }

WORKDIR="$(mktemp -d)"
CHROME_PID=""
cleanup() {
    if [ -n "$CHROME_PID" ]; then
        kill -TERM "$CHROME_PID" 2>/dev/null
        sleep 0.5
        pkill -KILL -P "$CHROME_PID" 2>/dev/null
        kill -KILL "$CHROME_PID" 2>/dev/null
        wait "$CHROME_PID" 2>/dev/null
    fi
    rm -rf "$WORKDIR"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

find_browser() {
    local c
    for c in \
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
        "/Applications/Chromium.app/Contents/MacOS/Chromium" \
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser" \
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge" \
        "$(command -v google-chrome 2>/dev/null)" \
        "$(command -v chromium 2>/dev/null)"
    do
        [ -n "$c" ] && [ -x "$c" ] && { printf '%s' "$c"; return; }
    done
    return 1
}

# ----------------------------------------------------------------- fetch ----
case "$FETCH" in
    file)
        [ -r "$HTML_FILE" ] || { log "Cannot read $HTML_FILE"; exit 1; }
        cp "$HTML_FILE" "$WORKDIR/page.html"
        log "Reading $HTML_FILE"
        ;;
    curl)
        log "Fetching (curl) $URL"
        code=$(curl -sL --compressed --max-time 120 -w '%{http_code}' \
                    -A "Mozilla/5.0 (compatible; docs-link-collector/1.0)" \
                    "$URL" -o "$WORKDIR/page.html")
        if [ "$code" != "200" ]; then
            log "Fetch failed (HTTP $code). Try --real-chrome."
            exit 1
        fi
        ;;
    real-chrome)
        bin="$(find_browser)" || { log "No Chrome/Chromium found."; exit 1; }
        command -v node >/dev/null 2>&1 || { log "node is required."; exit 1; }
        [ -f "$SCRIPT_DIR/cdp_fetch.js" ] || {
            log "Missing helper: $SCRIPT_DIR/cdp_fetch.js"; exit 1; }

        log "Fetching (real Chrome) $URL"
        profile="$WORKDIR/chrome"
        mkdir -p "$profile"
        "$bin" --remote-debugging-port=0 --user-data-dir="$profile" \
               --no-first-run --no-default-browser-check \
               --disable-background-networking --window-size=1280,900 \
               about:blank >/dev/null 2>&1 &
        CHROME_PID=$!

        tries=0
        while [ ! -s "$profile/DevToolsActivePort" ]; do
            tries=$((tries + 1))
            [ "$tries" -gt 100 ] && { log "Chrome did not start."; exit 1; }
            sleep 0.2
        done
        port="$(head -n 1 "$profile/DevToolsActivePort")"

        node "$SCRIPT_DIR/cdp_fetch.js" "$port" "$URL" 60000 \
            > "$WORKDIR/page.html" || { log "Chrome fetch failed."; exit 1; }
        ;;
esac

[ -s "$WORKDIR/page.html" ] || { log "Fetched page is empty."; exit 1; }
if grep -qi '<title>Access Denied</title>' "$WORKDIR/page.html"; then
    log "The site returned an Access Denied page."
    exit 1
fi

# --------------------------------------------------------------- extract ----
# Strip HTML comments first: markup inside <!-- --> is never rendered, so any
# href in there is not a link on the page.
if command -v perl >/dev/null 2>&1; then
    perl -0777 -pe 's/<!--.*?-->//gs' "$WORKDIR/page.html" > "$WORKDIR/clean.html"
else
    cp "$WORKDIR/page.html" "$WORKDIR/clean.html"
    log "perl not found; links inside HTML comments may be included."
fi

SCHEME="${URL%%://*}"
REST="${URL#*://}"
HOST="${REST%%/*}"
ORIGIN="$SCHEME://$HOST"
BASE_NOQUERY="${URL%%\?*}"; BASE_NOQUERY="${BASE_NOQUERY%%#*}"
BASE_DIR="${BASE_NOQUERY%/*}"

# Language segment of the source page, e.g. "en" — used to drop the
# translated copies of the same page that Red Hat links in the footer.
LANG_SEG="$(printf '%s' "$URL" | sed -nE 's#^[a-z]+://[^/]+/([a-z]{2}(-[a-z]{2})?)/.*#\1#p')"
[ -n "$LANG_SEG" ] || LANG_SEG="en"

tr '<' '\n' < "$WORKDIR/clean.html" \
    | grep -iE '^a[[:space:]]' > "$WORKDIR/tags.txt"

while IFS= read -r tag; do
    href="$(printf '%s' "$tag" \
            | grep -oiE "href=(\"[^\"]*\"|'[^']*')" | head -n 1 \
            | sed -E "s/^[hH][rR][eE][fF]=.//; s/.\$//")"
    [ -n "$href" ] || continue
    href="$(printf '%s' "$href" | sed -e 's/&amp;/\&/g' -e 's/&#38;/\&/g' \
                                      -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    case "$href" in
        ''|'#'*|mailto:*|javascript:*|tel:*|data:*) continue ;;
        http://*|https://*) ;;
        //*) href="$SCHEME:$href" ;;
        /*)  href="$ORIGIN$href" ;;
        *)   href="$BASE_DIR/$href" ;;
    esac
    href="${href%%#*}"
    [ -n "$href" ] || continue

    text=""
    case "$tag" in *'>'*) text="${tag#*>}" ;; esac
    text="$(printf '%s' "$text" \
            | sed -e 's/&amp;/\&/g' -e 's/&nbsp;/ /g' -e 's/&lt;/</g' \
                  -e 's/&gt;/>/g' -e 's/&quot;/"/g' \
                  -e 's/&#[0-9]*;/ /g' -e 's/[[:space:]][[:space:]]*/ /g' \
                  -e 's/^ //' -e 's/ $//')"

    printf '%s\t%s\n' "$href" "$text"
done < "$WORKDIR/tags.txt" > "$WORKDIR/pairs.tsv"

# ---------------------------------------------------------------- filter ----
: > "$WORKDIR/kept.tsv"
while IFS="$(printf '\t')" read -r link text; do
    [ -n "$link" ] || continue

    case "$SCOPE" in
        all) ;;
        same-host)
            case "$link" in "$ORIGIN"/*|"$ORIGIN") ;; *) continue ;; esac
            ;;
        docs)
            case "$link" in "$ORIGIN"/*) ;; *) continue ;; esac

            # Red Hat publishes two layouts and both are real documentation:
            #
            #   classic  /<lang>/documentation/<product>/<ver>/html-single/<guide>/index
            #   modular  /<lang>/documentation/<product>/<ver>/<topic-page>
            #
            # The modular form has no html/html-single segment at all, so a
            # filter written only for the classic form silently returns
            # nothing for those products.
            lpath="${link#"$ORIGIN"}"
            keep=0

            printf '%s' "$lpath" \
                | grep -qE "^/$LANG_SEG/documentation/[^/]+/[^/]+/(html|html-single)/[^/]+" \
                && keep=1

            if [ "$keep" -eq 0 ]; then
                # exactly one segment past the version, and not a format
                # directory or a PDF download link
                if printf '%s' "$lpath" \
                     | grep -qE "^/$LANG_SEG/documentation/[^/]+/[^/]+/[^/]+/?$" \
                   && ! printf '%s' "$lpath" \
                     | grep -qE "/(html|html-single|epub|pdf)/?$|/download_pdf-"
                then
                    keep=1
                fi
            fi

            [ "$keep" -eq 1 ] || continue
            ;;
    esac

    # Never list the page we were given
    [ "${link%/}" = "${BASE_NOQUERY%/}" ] && continue

    if [ "$HTML_SINGLE" -eq 1 ]; then
        # /html/<guide>[/anything] -> /html-single/<guide>/index
        link="$(printf '%s' "$link" \
                | sed -E "s#/html/([^/]+).*#/html-single/\1/index#" \
                | sed -E "s#/html-single/([^/]+)/?\$#/html-single/\1/index#")"
    fi

    printf '%s\t%s\n' "$link" "$text"
done < "$WORKDIR/pairs.tsv" \
    | awk -F'\t' '!seen[$1]++' > "$WORKDIR/kept.tsv"

COUNT=$(wc -l < "$WORKDIR/kept.tsv" | tr -d ' ')

# ---------------------------------------------------------------- output ----
if [ "$HEADER" -eq 1 ]; then
    printf '\n# collected from %s\n' "$URL"
    printf '# %s — %s page(s)\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$COUNT"
fi

if [ "$WITH_TEXT" -eq 1 ]; then
    awk -F'\t' '{ if ($2 != "") printf "\n# %s\n", $2; print $1 }' \
        "$WORKDIR/kept.tsv"
else
    cut -f1 "$WORKDIR/kept.tsv"
fi

log ""
log "Collected $COUNT page(s) from $URL"
[ "$COUNT" -eq 0 ] && log "Nothing matched. Try --same-host or --all."
exit 0
