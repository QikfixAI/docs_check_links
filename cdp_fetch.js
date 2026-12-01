#!/usr/bin/env node
//
// cdp_fetch.js — open a URL in an already-running Chrome via the DevTools
// protocol and print the fully rendered DOM to stdout.
//
// Usage: node cdp_fetch.js <devtools-port> <url> [timeout-ms]
//
// Used by docs_check_links.sh --real-chrome. Chrome is launched by that
// script in normal (non-headless) mode with a throwaway profile.

const [, , portArg, target, timeoutArg] = process.argv;

if (!portArg || !target) {
  console.error('usage: cdp_fetch.js <port> <url> [timeout-ms]');
  process.exit(2);
}

const PORT = Number(portArg);
const TIMEOUT = Number(timeoutArg || 60000);
const SETTLE_MS = 2500; // let late JS finish after readyState hits complete

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function makeClient(ws) {
  const pending = new Map();
  let nextId = 0;

  ws.onmessage = (ev) => {
    let msg;
    try {
      msg = JSON.parse(ev.data);
    } catch {
      return;
    }
    const slot = pending.get(msg.id);
    if (!slot) return;
    pending.delete(msg.id);
    if (msg.error) slot.reject(new Error(msg.error.message));
    else slot.resolve(msg.result);
  };

  return function send(method, params = {}) {
    const id = ++nextId;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      ws.send(JSON.stringify({ id, method, params }));
    });
  };
}

async function main() {
  // Ask Chrome to open the URL in a new tab.
  const res = await fetch(
    `http://127.0.0.1:${PORT}/json/new?${encodeURIComponent(target)}`,
    { method: 'PUT' }
  );
  if (!res.ok) throw new Error(`could not open tab (HTTP ${res.status})`);
  const tab = await res.json();
  if (!tab.webSocketDebuggerUrl) throw new Error('no debugger URL for tab');

  const ws = new WebSocket(tab.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    ws.onopen = resolve;
    ws.onerror = () => reject(new Error('could not connect to Chrome'));
  });

  const send = makeClient(ws);

  // Poll readyState rather than waiting on a load event we may have missed.
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    try {
      const r = await send('Runtime.evaluate', {
        expression: 'document.readyState',
        returnByValue: true,
      });
      if (r.result.value === 'complete') break;
    } catch {
      /* tab still navigating; retry */
    }
    await sleep(300);
  }

  await sleep(SETTLE_MS);

  const out = await send('Runtime.evaluate', {
    expression: 'document.documentElement.outerHTML',
    returnByValue: true,
  });

  process.stdout.write(out.result?.value ?? '');

  ws.close();
  await fetch(`http://127.0.0.1:${PORT}/json/close/${tab.id}`).catch(() => {});
}

main().catch((err) => {
  console.error(err.message);
  process.exit(1);
});
