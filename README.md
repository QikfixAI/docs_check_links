# docs_check_links

## Disclaimer
This project is `NOT` delivered and/or released by Red Hat. This is an
independent project to help customers and the Red Hat Support team find
broken links in `documentation pages` for reporting or troubleshooting
purposes. Also, this is not changing anything, just fetching public
documentation pages and checking the links on them.

---

Fetch a documentation page, extract every link on it, check each one, and
report anything that is not HTTP 200 — along with the link text to search for
so you can actually find the broken link in the page. A companion script,
`collect_links.sh`, builds the list of pages to check from a product landing
page, so you do not have to type them out.

Built for `docs.redhat.com`, which sits behind an Akamai bot filter and
returns **403 Access Denied** to `curl`, `wget`, and headless Chrome alike.
The `--real-chrome` mode works around that by driving an ordinary,
non-headless Chrome over the DevTools protocol — a normal page load of public
documentation, with no spoofed headers or faked fingerprints.

## Quick start

**1. Collect the pages to check.** Point `collect_links.sh` at a
documentation landing page and it prints every documentation page that page
links to, one URL per line, ready to append to `add_links_here.txt`:

```bash
./collect_links.sh "<LANDING PAGE URL>" >> add_links_here.txt
```

Open the file afterwards and delete anything you do not want checked. If you
already know which pages you care about, skip this and list them by hand.

**2. Check them.** Run the checker over everything in `add_links_here.txt`:

```bash
./docs_check_links.sh --urls --real-chrome --verify-blocked
```

Or a single page:

```bash
./docs_check_links.sh --real-chrome --verify-blocked \
  --report ./results/mypage "<URL>"
```

Either way it will:

1. Open each page in a real Chrome and grab the fully rendered DOM.
2. Extract every `<a href>`, along with the text the link displays.
3. Check each link with `curl`.
4. Re-check anything that came back 403 in Chrome, for its true status.
5. Write the results to a directory per page.

A Chrome window opens for a few seconds during the fetch, and again during
the re-check.

On a page you have not checked before, add `--limit 20` to confirm it is
finding links before committing to a full run.

## Collecting pages: `collect_links.sh`

Building the list of pages by hand is the tedious part, so `collect_links.sh`
does it for you. Give it a product landing page and it prints every
documentation page linked from it:

```bash
./collect_links.sh "https://docs.redhat.com/en/documentation/red_hat_satellite/6.19"
./collect_links.sh "<URL>" >> add_links_here.txt     # straight into the list
./collect_links.sh "<URL>" --with-text               # each URL under its link text
```

Everything it says about itself goes to stderr, so stdout stays a clean list
you can redirect. The output carries a `# collected from …` header comment,
which the checker ignores.

It uses the same real-Chrome fetch as the checker (needed for
`docs.redhat.com`), strips HTML comments, drops duplicates, and never lists
the landing page itself.

By default it keeps only documentation pages on the same host, in either
layout Red Hat publishes:

```
classic  /<lang>/documentation/<product>/<ver>/html-single/<guide>/index
modular  /<lang>/documentation/<product>/<ver>/<topic-page>
```

Guide links written as `/html/<guide>` are rewritten to
`/html-single/<guide>/index`, so one request covers the whole guide instead
of one per chapter. Use `--as-is` to keep them exactly as written.

If nothing comes back, the filter was too narrow for that site — widen it
with `--same-host` or `--all`.

```
--real-chrome   fetch with a real, non-headless Chrome (default)
--curl          fetch with curl instead; faster, blocked by some CDNs
--file PATH     read HTML from a local file (pass the original URL too)
--same-host     keep every link on the same host, not just doc pages
--all           keep every http/https link, no filtering
--as-is         do not rewrite /html/<guide> to /html-single/<guide>/index
--with-text     precede each URL with a comment giving its link text
--no-header     omit the leading "# collected from ..." comment block
--help          show usage
```

## Checking many pages: `add_links_here.txt`

List one URL per line. Lines starting with `#` are ignored, as are blank
lines and anything that is not an `http`/`https` URL.

```
# RHOAI 3.5
https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html-single/release_notes/index

# Satellite
https://docs.redhat.com/en/documentation/red_hat_satellite/6.19/html-single/release_notes/index
```

A `#` only starts a comment at the beginning of a line, so URLs containing a
`#fragment` are fine.

```bash
./docs_check_links.sh --urls --real-chrome --verify-blocked   # default file
./docs_check_links.sh --urls other-list.txt --real-chrome     # another file
```

Each page gets its own results directory, named automatically from its URL:

```
results/
  red_hat_openshift_ai_self-managed_3.5_release_notes/
  red_hat_openshift_ai_self-managed_3.5_deploy_models_using_distributed_inference_with_llm-d/
  red_hat_satellite_6.19_release_notes/
```

The name is built from the whole documentation path, not just the last
segment — `release_notes` is the tail of *every* product's release notes, so a
last-segment name would have one product silently overwrite another. Filler
segments (`en`, `documentation`, `html-single`) are dropped. Use
`--report DIR` to change the parent directory (default `./results`).

At the end you get a batch summary naming the pages that need attention, and
exit status `1` if any page has broken links.

## Requirements

| Needed for | Requirement |
| --- | --- |
| always | `bash`, `curl` |
| `--real-chrome`, `--verify-blocked`, `--browser` | Google Chrome (or Chromium/Brave/Edge) |
| `--real-chrome`, `--verify-blocked` | `node` (uses the built-in `WebSocket`, so Node 22+) |

No npm install, no dependencies.

## Output

Printed as the run progresses:

```
[ 12/216] 200  https://example.com/docs
[ 13/216] 404  https://example.com/gone
                ↳ linked from the text: "Configuring the widget"
```

| Colour | Meaning |
| --- | --- |
| green | returned 200 |
| red | genuinely broken — 404, 500, or a host that does not resolve |
| yellow | could not be verified either way; worth an eyeball |

### Result files

Every run writes four files to its results directory:

| File | Contents |
| --- | --- |
| `ok.txt` | links that returned 200 |
| `broken.txt` | the ones to fix |
| `blocked.txt` | links that could not be verified |
| `report.txt` | counts, page URL, timestamp, and all three lists, formatted for reading |
| `INCOMPLETE` | present only if the run did not finish — see below |

The first three are **tab-separated**, three fields:

```
<status>	<url>	<link text as shown on the page>
```

The third field is the point: searching a 4 MB page for a URL is painful,
searching it for *"View workbench scheduling status"* is not.

```bash
awk -F'\t' '{print $3}' results/*/broken.txt   # just the text to search for
cut -f2 results/*/broken.txt                   # just the URLs
wc -l results/*/broken.txt                     # how bad is it
```

Link text is truncated at the first *nested* tag, so
`<a href="…">Using <code>oc</code></a>` yields `Using `. That is normally
enough to locate it. Links with no text at all — icons, logo links — leave the
third field empty.

**Exit code** is `1` if anything is broken, `0` otherwise, so this drops into
CI or a pre-publish check.

### Re-running over existing results

Results are written to the same directory each time: the four files are
overwritten wholesale, so nothing accumulates and no stale entry survives a
completed run. Any other file you keep in there is left alone.

Results are only written at the very *end* of a run, though, so a run that
dies partway — failed fetch, a 403, Ctrl-C — would otherwise leave the
previous run's files sitting there looking current. To prevent that, an
`INCOMPLETE` file is written when the run starts and deleted only when
results are successfully written. If you see it, everything else in that
directory is from an earlier run and may be stale.

A failed run never destroys your previous results; it just labels them. In
batch mode the leftover marker is detected per page and called out:

```
pages that failed to run: 1
Needs attention:
  some_page (INCOMPLETE - results are stale)
```

## How a link is checked

`HEAD` first, then `GET` on anything that is not 200. The second request is not
optional: `redhat.com` returns **404 to HEAD but 200 to GET** on some URLs, so
a HEAD-only checker reports false positives. A link is never called broken
without a real GET confirming it.

Skipped entirely: in-page anchors (`#section`), `mailto:`, `javascript:`,
`tel:`, `data:`. Fragments are stripped before checking, since they never
change the HTTP response. Relative links resolve against the page URL.

**HTML comments are stripped before extraction.** Markup inside `<!-- -->` is
never rendered, so an `href` in there is not a link on the page. This matters
on Red Hat pages specifically: their site template carries an IE 8
conditional comment holding a dead `announcements/2120951` link, which
otherwise gets reported as a 404 on *every single page* — with link text
("Read the announcement") that you cannot find in the page, because it is not
there. Stripping comments needs `perl`; without it the script warns and
carries on using the raw page.

### 403 is not "broken"

A CDN bot filter answers 403 to a link checker while the page itself is fine
in a browser. Those land in a separate yellow bucket rather than being counted
as broken. On a Red Hat docs page this matters a lot — roughly a quarter of
the links point back at `docs.redhat.com` and every one of them will 403.

`--verify-blocked` resolves them properly by re-checking each in a real Chrome
and reading the true status off the main-document response. Use it whenever
you want a definitive answer rather than a pile of maybes. On the pages tested
it reduced "unverifiable" to zero.

## Fetch modes

| Mode | Works on docs.redhat.com | Notes |
| --- | --- | --- |
| *(default, curl)* | no — 403 | fine for sites without a bot filter |
| `--browser` | no — 403 | headless Chrome; self-identifies as `HeadlessChrome` |
| `--chrome-app` | yes | AppleScript; needs a Chrome setting enabled (below) |
| `--real-chrome` | **yes** | recommended; fully automatic |
| `--file` | n/a | reads a page you already saved |

`--real-chrome` supersedes the other two browser modes; they are kept because
they are useful on other sites. `--chrome-app` additionally requires
**Chrome → View → Developer → Allow JavaScript from Apple Events**.

### Re-checking without re-fetching

Every `--real-chrome` run saves a copy of the page next to the script, named
after the URL. Re-run against that instead of hitting the site again:

```bash
./docs_check_links.sh --file saved_red_hat_satellite_6.19_release_notes.html \
  --verify-blocked --report ./results/satellite "<original URL>"
```

Passing the original URL keeps relative links resolving correctly.

## All options

```
--urls [FILE]      check every URL in FILE (default add_links_here.txt)
--browser          fetch with headless Chrome
--browser-path P   path to the Chrome binary (default: autodetect)
--real-chrome      fetch with a real, non-headless Chrome via DevTools
--chrome-app       fetch with your normal Chrome via AppleScript (macOS)
--file PATH        read HTML from a local file instead of downloading
--limit N          only check the first N links
--timeout S        per-link timeout in seconds (default 20)
--verify-blocked   re-check 403/429 links in a real Chrome for a true status
--strict-403       count 403/429 as broken instead of unverified
--report DIR       where results go (a directory per page under it with --urls)
--only-bad         print only links that are not 200
--no-color         disable coloured output
--color            force coloured output (e.g. when piping to a pager)
--help             show usage
```

## Files

Required — the tool does not work without these:

| File | Purpose |
| --- | --- |
| `docs_check_links.sh` | the checker |
| `cdp_fetch.js` | fetches a rendered page over DevTools (needed by `--real-chrome`) |
| `cdp_check.js` | checks URLs in Chrome for true status codes (needed by `--verify-blocked`) |

The two Node helpers must sit next to the shell scripts, which look for them
in their own directory. You never run them yourself.

Optional helpers:

| File | Purpose |
| --- | --- |
| `collect_links.sh` | collects documentation pages from a landing page (uses `cdp_fetch.js`) |
| `clean.sh` | deletes the generated files — see below |

Yours to keep:

| File | Purpose |
| --- | --- |
| `add_links_here.txt` | your list of pages; recreate it freely |
| `README.md` | this file |

Generated, safe to delete at any time:

| Path | What it is |
| --- | --- |
| `saved_*.html` | cached page copies, one per `--real-chrome` run; rewritten on the next run. These get large — tens of MB across a full batch. |
| `results/` | the reports themselves; regenerated on each run |

Deleting `saved_*.html` only costs you the ability to re-check a page offline
with `--file`; the next run re-fetches it.

### Cleaning up: `clean.sh`

Rather than picking through the directory by hand, `clean.sh` removes the
generated files for you: the `saved_*.html` caches, `results/`, and leftover
cruft (`.DS_Store`, `*.tmp`, `page.clean.html`). It prints exactly what it
will delete, with a count and total size, and asks before touching anything.

```bash
./clean.sh              # list what would go, then ask
./clean.sh --dry-run    # list only, never delete
./clean.sh --yes        # delete without asking (for scripts)
./clean.sh --saved      # only the saved_*.html page caches
./clean.sh --results    # only the results/ directory
```

Nothing the tool needs is ever a target: `docs_check_links.sh`,
`collect_links.sh`, the two Node helpers, `add_links_here.txt` and
`README.md` are all kept. As further protection it refuses to run in a
directory that does not contain `docs_check_links.sh`, or directly in `/`,
`/Users`, `/home`, or your home directory.

With no terminal to prompt on — piped, cron, CI — it stops and tells you to
pass `--yes` rather than deleting unasked.

## Notes and limitations

- Links are checked **sequentially**, on purpose — it keeps the load on the
  target site modest. Budget roughly 2–5 minutes for 150–200 links, plus about
  2s per link in the `--verify-blocked` pass.
- Chrome runs with a **throwaway profile** in a temp directory. Your real
  Chrome profile, cookies, and sessions are never touched. Chrome is torn down
  on every exit path, including Ctrl-C, so no stray browser is left running.
- Every wait in the Chrome verify pass is bounded: each DevTools command has a
  deadline, a dropped socket fails in-flight commands rather than hanging, and
  the whole pass runs under a watchdog. Requests are paced 800ms apart with up
  to 3 attempts, which also avoids CDN throttling.
- A link that times out in Chrome is re-confirmed with `curl` before being
  called broken. If it still cannot be resolved it is reported as `n/a`
  (unverified), not as a failure.
- JavaScript-rendered pages can emit a **different set of links per load**, so
  the totals move between runs on the same page. The broken list is stable;
  treat that as the signal rather than the counts.
- Only `<a href>` is extracted — not `<img src>`, `<link href>`, or URLs that
  appear only in page text.
- A page that yields zero links still produces a results directory, with
  `report.txt` saying so. Silence would be indistinguishable from a page that
  was never checked.

<br><br><br>
If you have questions, doubts, ideas, don't be shy, contact me at waldirio@gmail.com / waldirio@redhat.com, or fill up a new issue.
<p>
Thank you!<br>
Waldirio