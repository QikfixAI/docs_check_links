#!/usr/bin/env node
//
// cdp_check.js — check a list of URLs in a real Chrome via the DevTools
// protocol and print the true HTTP status of each main-document response.
//
// Usage: node cdp_check.js <devtools-port> <urls-file>
// Output (stdout): one "<status> <url>" line per input URL, "ERR" if it
//                  never loaded. Progress goes to stderr.
//
// Used by docs_check_links.sh --verify-blocked, to resolve links that a CDN
// bot filter refuses to answer for plain HTTP clients.
//
// Every wait in here is bounded. A CDP command can go unanswered (Chrome
// busy on a multi-megabyte page) and the socket can drop mid-run; if either
// is awaited without a deadline the process hangs forever instead of just
// reporting that one link as unverified.

const fs = require('fs');

const [, , portArg, urlsFile] = process.argv;
if (!portArg || !urlsFile) {
  console.error('usage: cdp_check.js <port> <urls-file>');
  process.exit(2);
}

const PORT = Number(portArg);
const CMD_TIMEOUT = 15000; // max wait for any single CDP command reply
const NAV_TIMEOUT = 20000; // max wait for the document response after navigate
const ATTEMPTS = 3;
const PACE_MS = 800; // gap between links; avoids CDN throttling and stalls

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const urls = fs
  .readFileSync(urlsFile, 'utf8')
  .split('\n')
  .map((s) => s.trim())
  .filter(Boolean);

// Overall budget, so the pass can never outlive a sane bound.
const GLOBAL_DEADLINE =
  Date.now() + urls.length * (NAV_TIMEOUT + PACE_MS) + 60000;

async function main() {
  const res = await fetch(`http://127.0.0.1:${PORT}/json/new?about:blank`, {
    method: 'PUT',
  });
  if (!res.ok) throw new Error(`could not open tab (HTTP ${res.status})`);
  const tab = await res.json();

  const ws = new WebSocket(tab.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error('timed out opening socket')), 15000);
    ws.onopen = () => {
      clearTimeout(t);
      resolve();
    };
    ws.onerror = () => {
      clearTimeout(t);
      reject(new Error('could not connect to Chrome'));
    };
  });

  const pending = new Map();
  let nextId = 0;
  let mainFrameId = null;
  let statusForNav = null;
  let socketDead = null;

  // A dropped socket must fail every in-flight command, not leave it hanging.
  const killPending = (reason) => {
    socketDead = reason;
    for (const [, slot] of pending) slot.reject(new Error(reason));
    pending.clear();
  };
  ws.onclose = () => killPending('socket closed');
  ws.onerror = () => killPending('socket error');

  ws.onmessage = (ev) => {
    let msg;
    try {
      msg = JSON.parse(ev.data);
    } catch {
      return;
    }

    if (msg.id && pending.has(msg.id)) {
      const slot = pending.get(msg.id);
      pending.delete(msg.id);
      clearTimeout(slot.timer);
      if (msg.error) slot.reject(new Error(msg.error.message));
      else slot.resolve(msg.result);
      return;
    }

    if (msg.method === 'Network.responseReceived') {
      const p = msg.params;
      if (
        p.type === 'Document' &&
        statusForNav === null &&
        (mainFrameId === null || p.frameId === mainFrameId)
      ) {
        statusForNav = p.response.status;
      }
    }
  };

  // Every command is bounded; an unanswered one rejects instead of hanging.
  const send = (method, params = {}) => {
    if (socketDead) return Promise.reject(new Error(socketDead));
    const id = ++nextId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new Error(`${method} timed out`));
      }, CMD_TIMEOUT);
      pending.set(id, { resolve, reject, timer });
      try {
        ws.send(JSON.stringify({ id, method, params }));
      } catch (e) {
        clearTimeout(timer);
        pending.delete(id);
        reject(e);
      }
    });
  };

  await send('Network.enable');
  await send('Page.enable');

  try {
    const tree = await send('Page.getFrameTree');
    mainFrameId = tree.frameTree?.frame?.id ?? null;
  } catch {
    mainFrameId = null;
  }

  async function probe(url) {
    statusForNav = null;
    // Best effort: a stalled stopLoading must not block the navigation.
    await send('Page.stopLoading').catch(() => {});

    const nav = await send('Page.navigate', { url });
    if (nav.frameId) mainFrameId = nav.frameId;
    if (nav.errorText) throw new Error(nav.errorText);

    const deadline = Date.now() + NAV_TIMEOUT;
    while (statusForNav === null && Date.now() < deadline) {
      if (socketDead) throw new Error(socketDead);
      await sleep(150);
    }
    return statusForNav;
  }

  let n = 0;
  for (const url of urls) {
    n++;

    if (Date.now() > GLOBAL_DEADLINE || socketDead) {
      // Emit the remainder rather than exiting silently, so the caller can
      // still account for every link it asked about.
      process.stdout.write(`ERR ${url}\n`);
      process.stderr.write(`  [${n}/${urls.length}] ERR  ${url} (gave up)\n`);
      continue;
    }

    if (n > 1) await sleep(PACE_MS);

    let status = null;
    for (let attempt = 0; attempt < ATTEMPTS && status === null; attempt++) {
      if (attempt > 0) await sleep(1500);
      try {
        status = await probe(url);
      } catch {
        status = null;
        if (socketDead) break;
      }
    }

    const label = status === null ? 'ERR' : String(status);
    process.stdout.write(`${label} ${url}\n`);
    process.stderr.write(`  [${n}/${urls.length}] ${label.padEnd(4)} ${url}\n`);
  }

  await send('Page.navigate', { url: 'about:blank' }).catch(() => {});
  ws.close();
  await fetch(`http://127.0.0.1:${PORT}/json/close/${tab.id}`).catch(() => {});
}

main()
  .then(() => process.exit(0))
  .catch((err) => {
    console.error(err.message);
    process.exit(1);
  });
