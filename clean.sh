#!/bin/bash
#
# clean.sh — remove the generated files: cached pages, reports, and OS cruft.
#
# Lists what it will delete and asks before doing it. Nothing the tool needs
# to run is ever touched: docs_check_links.sh, collect_links.sh, the two Node
# helpers, add_links_here.txt and README.md are all protected.
#
# Usage:
#   ./clean.sh              # show what would go, then ask
#   ./clean.sh --dry-run    # show only, never delete
#   ./clean.sh --yes        # delete without asking (for scripts)
#   ./clean.sh --saved      # only the saved_*.html page caches
#   ./clean.sh --results    # only the results/ directory
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Refuse to run anywhere that is not this project: a mistyped path here
# deletes files, so verify the directory looks like the real thing.
if [ ! -f "$SCRIPT_DIR/docs_check_links.sh" ]; then
    echo "Refusing to run: $SCRIPT_DIR does not look like the docs_check_links project." >&2
    exit 1
fi
case "$SCRIPT_DIR" in
    /|/Users|/home|"$HOME")
        echo "Refusing to run directly in $SCRIPT_DIR." >&2
        exit 1 ;;
esac

DRY_RUN=0
ASSUME_YES=0
WANT_SAVED=1
WANT_RESULTS=1
WANT_CRUFT=1

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run|-n) DRY_RUN=1; shift ;;
        --yes|-y)     ASSUME_YES=1; shift ;;
        --saved)      WANT_SAVED=1; WANT_RESULTS=0; WANT_CRUFT=0; shift ;;
        --results)    WANT_SAVED=0; WANT_RESULTS=1; WANT_CRUFT=0; shift ;;
        -h|--help)
            sed -n '2,16p' "$0" | sed -n '/^#/p' | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

if [ -t 1 ]; then
    RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'
    BOLD=$'\033[1m'; DIM=$'\033[2m'; RESET=$'\033[0m'
else
    RED=""; GREEN=""; YELLOW=""; BOLD=""; DIM=""; RESET=""
fi

cd "$SCRIPT_DIR" || exit 1

# ------------------------------------------------- collect what will go ----
TARGETS=""
add_target() { [ -e "$1" ] && TARGETS="$TARGETS$1"$'\n'; }

if [ "$WANT_SAVED" -eq 1 ]; then
    for f in saved_*.html; do add_target "$f"; done
fi
[ "$WANT_RESULTS" -eq 1 ] && add_target "results"
if [ "$WANT_CRUFT" -eq 1 ]; then
    add_target ".DS_Store"
    for f in *.tmp page.clean.html; do add_target "$f"; done
fi

# Strip the empty line an unmatched glob would leave behind
TARGETS="$(printf '%s' "$TARGETS" | sed '/^$/d')"

if [ -z "$TARGETS" ]; then
    printf '%sNothing to clean.%s\n' "$GREEN" "$RESET"
    exit 0
fi

N=$(printf '%s\n' "$TARGETS" | wc -l | tr -d ' ')
SIZE=$(printf '%s\n' "$TARGETS" | tr '\n' '\0' | du -ch --files0-from=- 2>/dev/null | tail -1 | cut -f1)
[ -n "$SIZE" ] || SIZE=$(printf '%s\n' "$TARGETS" | xargs du -ch 2>/dev/null | tail -1 | cut -f1)

printf '%sWill remove from %s:%s\n\n' "$BOLD" "$SCRIPT_DIR" "$RESET"
printf '%s\n' "$TARGETS" | while IFS= read -r t; do
    if [ -d "$t" ]; then
        printf '  %s%s/%s  %s(directory, %s file(s))%s\n' \
            "$YELLOW" "$t" "$RESET" "$DIM" "$(find "$t" -type f | wc -l | tr -d ' ')" "$RESET"
    else
        printf '  %s%s%s\n' "$YELLOW" "$t" "$RESET"
    fi
done

printf '\n%s%s item(s), %s%s\n' "$BOLD" "$N" "${SIZE:-unknown size}" "$RESET"
printf '%sKept: docs_check_links.sh, collect_links.sh, cdp_*.js, add_links_here.txt, README.md%s\n' \
    "$DIM" "$RESET"

if [ "$DRY_RUN" -eq 1 ]; then
    printf '\n%sDry run — nothing was deleted.%s\n' "$GREEN" "$RESET"
    exit 0
fi

# ------------------------------------------------------------- confirm ----
if [ "$ASSUME_YES" -eq 0 ]; then
    reply=""
    if [ -t 0 ] || { [ -c /dev/tty ] && exec 3< /dev/tty; } 2>/dev/null; then
        printf '\n%sDelete these? [y/N] %s' "$BOLD" "$RESET"
        if [ -t 0 ]; then
            read -r reply || reply=""
        else
            read -r reply <&3 || reply=""
            exec 3<&-
        fi
    else
        # No terminal to ask on (piped, cron, CI). Deleting unasked here
        # would be the wrong default, so stop and point at --yes.
        printf '\n%sNo terminal available to confirm on.%s\n' "$YELLOW" "$RESET"
        printf 'Re-run with --yes to delete without a prompt.\n'
        exit 1
    fi
    case "$reply" in
        y|Y|yes|YES) ;;
        *) printf '%sCancelled — nothing was deleted.%s\n' "$GREEN" "$RESET"
           exit 0 ;;
    esac
fi

# -------------------------------------------------------------- delete ----
removed=0
printf '%s\n' "$TARGETS" | while IFS= read -r t; do
    rm -rf -- "$t" && printf '  %sremoved%s %s\n' "$DIM" "$RESET" "$t"
done
removed=$(printf '%s\n' "$TARGETS" | wc -l | tr -d ' ')

printf '\n%sRemoved %s item(s).%s\n' "$GREEN" "$removed" "$RESET"
exit 0
