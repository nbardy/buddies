/**
 * browser.mjs — one headless Chrome, many tabs, over raw CDP (no puppeteer).
 * Unlike tools/lib/headless-chrome.mjs (one tab, read-only, frozen clock) this
 * lets a page WRITE and reports everything that went wrong in it.
 */
import { spawn } from 'node:child_process';
import * as fs from 'node:fs';
import * as os from 'node:os';
import * as path from 'node:path';
import { gunzipSync } from 'node:zlib';

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const CHROME = [
  process.env.E2E_CHROME,
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  '/Applications/Chromium.app/Contents/MacOS/Chromium',
  '/usr/bin/google-chrome',
  '/usr/bin/google-chrome-stable',
  '/usr/bin/chromium',
  '/usr/bin/chromium-browser',
].filter(Boolean);

/** Installed before any page script: records WebSocket failures the page itself never reports. */
const PAGE_SPY = `(() => {
  const spy = (window.__e2e = { ws: [], errors: [] });
  const Real = window.WebSocket;
  window.WebSocket = new Proxy(Real, {
    construct(target, args) {
      const socket = new target(...args);
      const url = String(args[0]);
      socket.addEventListener('error', () => spy.ws.push('error ' + url));
      socket.addEventListener('close', (e) => {
        // 1000/1001 are normal; 1005/1006 appear when the page unloads mid-flight.
        if (![1000, 1001].includes(e.code) && !spy.unloading) spy.ws.push('close ' + e.code + ' ' + (e.reason || '') + ' ' + url);
      });
      return socket;
    },
  });
  window.addEventListener('pagehide', () => { spy.unloading = true; });
})();`;

/** A received frame's text. CDP reports a binary frame (opcode 2, the gzipped big hello:
 *  crates/unleashd-server/src/ws.rs `gzip_if_big`) as base64. */
function framePayload(response) {
  if (response.opcode !== 2) return response.payloadData;
  try {
    return gunzipSync(Buffer.from(response.payloadData, 'base64')).toString();
  } catch {
    return '';
  }
}

/** The app's socket has delivered the conversation list: a `hello` no longer `loading`, or the
 *  `ready` that ends a loading hello (the same rule the contract and discovery use). Until then
 *  a page can paint its shell while its rows, and the views built on them, are still absent. */
function settles(payload) {
  if (!payload.includes('"type":"hello"') && !payload.includes('"type":"ready"')) return false;
  try {
    const frame = JSON.parse(payload);
    return (frame.type === 'hello' && !frame.loading) || frame.type === 'ready';
  } catch {
    return false;
  }
}

class Cdp {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Set();
    ws.addEventListener('message', (event) => {
      const msg = JSON.parse(event.data);
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(`${msg.error.message}`));
        else resolve(msg.result);
      }
      for (const listener of this.listeners) listener(msg);
    });
  }
  send(method, params = {}, sessionId) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
  }
}

export async function launchBrowser() {
  const chrome = CHROME.find((p) => fs.existsSync(p));
  if (!chrome) throw new Error(`No Chrome found; set E2E_CHROME. Looked in ${CHROME.join(', ')}`);
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'unleashd-e2e-chrome-'));
  const child = spawn(
    chrome,
    [
      '--headless=new',
      '--remote-debugging-port=0',
      `--user-data-dir=${profile}`,
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-extensions',
      '--disable-gpu',
      '--use-angle=swiftshader',
      '--enable-unsafe-swiftshader',
      '--no-sandbox',
      '--disable-background-timer-throttling',
      '--disable-renderer-backgrounding',
      '--disable-backgrounding-occluded-windows',
      'about:blank',
    ],
    { stdio: 'ignore' }
  );
  const exited = new Promise((resolve) => child.once('exit', resolve));
  let cdp;
  const close = async () => {
    try {
      cdp?.ws.close();
    } catch {}
    child.kill('SIGKILL');
    await exited;
    fs.rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 100 });
  };
  try {
    const portFile = path.join(profile, 'DevToolsActivePort');
    const deadline = Date.now() + 20_000;
    let port;
    while (!port && Date.now() < deadline) {
      if (fs.existsSync(portFile)) port = Number(fs.readFileSync(portFile, 'utf8').split('\n')[0]);
      else await sleep(100);
    }
    if (!port) throw new Error('Chrome exposed no DevTools port in 20s');
    const version = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
    const ws = new WebSocket(version.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => {
      ws.addEventListener('open', resolve, { once: true });
      ws.addEventListener('error', () => reject(new Error('CDP connect failed')), { once: true });
    });
    cdp = new Cdp(ws);
  } catch (error) {
    await close();
    throw error;
  }

  /** A fresh tab (shares the browser's cookies, so one login covers all). */
  async function openPage(viewport) {
    const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
    const send = (method, params) => cdp.send(method, params, sessionId);
    const problems = []; // { kind, text }
    const inFlight = new Map();
    const unsettledSockets = new Set();
    const wsFrames = []; // payloads received, for waitForFrame
    let lastChange = Date.now();
    const problem = (kind, text) => problems.push({ kind, text: String(text).slice(0, 600) });
    const requests = new Map();

    cdp.listeners.add((msg) => {
      if (msg.sessionId !== sessionId) return;
      const p = msg.params;
      switch (msg.method) {
        case 'Runtime.consoleAPICalled':
          if (p.type === 'error')
            problem(
              'console.error',
              p.args.map((a) => a.value ?? a.description ?? a.type).join(' ')
            );
          break;
        case 'Runtime.exceptionThrown':
          problem(
            'exception',
            p.exceptionDetails.exception?.description ?? p.exceptionDetails.text
          );
          break;
        case 'Network.requestWillBeSent':
          requests.set(p.requestId, { method: p.request.method, url: p.request.url });
          // A `new Worker(url)` main script (Script, initiator "other") finishes in the worker's
          // own target, never this session: tracked, it held every channel page "busy" until
          // the idle timeout (10 s, ~18 s a page with the nav clicks).
          if (
            p.type !== 'WebSocket' &&
            p.type !== 'EventSource' &&
            !(p.type === 'Script' && p.initiator?.type === 'other')
          )
            inFlight.set(p.requestId, p.request.url);
          lastChange = Date.now();
          break;
        case 'Network.responseReceived':
          if (p.response.status >= 400 && p.type !== 'WebSocket') {
            const r = requests.get(p.requestId);
            problem('http', `${p.response.status} ${r?.method ?? ''} ${p.response.url}`);
          }
          break;
        case 'Network.loadingFailed':
          inFlight.delete(p.requestId);
          lastChange = Date.now();
          // ERR_ABORTED is a navigation or an aborted fetch, not a failure.
          if (!p.canceled && p.errorText !== 'net::ERR_ABORTED') {
            const r = requests.get(p.requestId);
            problem('network', `${p.errorText} ${r?.method ?? ''} ${r?.url ?? ''}`);
          }
          break;
        case 'Network.loadingFinished':
          inFlight.delete(p.requestId);
          lastChange = Date.now();
          break;
        case 'Network.webSocketCreated':
          unsettledSockets.add(p.requestId);
          lastChange = Date.now();
          break;
        case 'Network.webSocketFrameReceived':
          {
            const payload = framePayload(p.response);
            if (settles(payload)) unsettledSockets.delete(p.requestId);
            wsFrames.push(payload);
          }
          lastChange = Date.now();
          break;
        case 'Network.webSocketClosed':
          unsettledSockets.delete(p.requestId);
          break;
        case 'Network.webSocketFrameError':
          problem('ws', `frame error ${p.errorMessage}`);
          break;
      }
    });
    for (const domain of ['Page', 'Runtime', 'Network']) await send(`${domain}.enable`);
    await send('Page.addScriptToEvaluateOnNewDocument', { source: PAGE_SPY });
    if (viewport) {
      await send('Emulation.setDeviceMetricsOverride', { deviceScaleFactor: 1, ...viewport });
      await send('Emulation.setTouchEmulationEnabled', {
        enabled: !!viewport.mobile,
        maxTouchPoints: 5,
      });
    }

    const evaluate = async (expression) => {
      const result = await send('Runtime.evaluate', {
        expression,
        returnByValue: true,
        awaitPromise: true,
      });
      if (result.exceptionDetails)
        throw new Error(result.exceptionDetails.exception?.description ?? 'evaluate failed');
      return result.result?.value;
    };

    const page = {
      problems,
      evaluate,
      async goto(url) {
        const loaded = new Promise((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error(`load timeout ${url}`)), 30_000);
          const listener = (msg) => {
            if (msg.sessionId === sessionId && msg.method === 'Page.loadEventFired') {
              clearTimeout(timer);
              cdp.listeners.delete(listener);
              resolve();
            }
          };
          cdp.listeners.add(listener);
        });
        const { errorText } = await send('Page.navigate', { url });
        if (errorText) throw new Error(`navigate ${url}: ${errorText}`);
        await loaded;
      },
      /**
       * Ready = the renderer's main thread reached an idle period, no HTTP request is open,
       * nothing moved on the network (HTTP or a WS frame) for `quietMs`, and every socket the
       * page opened has settled (see `settles`). Polling through
       * requestIdleCallback means a busy renderer delays the verdict instead of fooling it.
       * Returns false at `timeoutMs`; the caller's checks then run on whatever is there.
       */
      async ready({ quietMs = 100, timeoutMs = 10_000 } = {}) {
        const deadline = Date.now() + timeoutMs;
        let quietPolls = 0;
        while (Date.now() < deadline) {
          await evaluate(
            'new Promise((r) => requestIdleCallback(() => r(0), { timeout: 250 }))'
          ).catch(() => {}); // a navigation mid-evaluate destroys the context: poll again
          const quiet =
            inFlight.size === 0 &&
            unsettledSockets.size === 0 &&
            Date.now() - lastChange >= quietMs;
          // Two quiet idle polls in a row: a fetch a render issues just before the idle period
          // can reach us after the evaluate's answer. With one poll, a chat page under load was
          // "ready" before its context-breakdown request, and the 404 landed inside the compose
          // step's tolerated window instead of failing the page.
          quietPolls = quiet ? quietPolls + 1 : 0;
          if (quietPolls >= 2) return true;
          await sleep(50);
        }
        return false;
      },
      /** How many WS frames the page has received: a mark for `waitForFrame`. */
      frameMark: () => wsFrames.length,
      /** True once a WS frame received after `mark` satisfies `test`; false at timeoutMs. */
      async waitForFrame(test, mark, timeoutMs) {
        const deadline = Date.now() + timeoutMs;
        while (Date.now() < deadline) {
          if (wsFrames.slice(mark).some(test)) return true;
          await sleep(25);
        }
        return false;
      },
      async wsFailures() {
        return (await evaluate('window.__e2e ? window.__e2e.ws.splice(0) : []')) ?? [];
      },
      /** Real mouse click at a point. */
      async clickAt(x, y) {
        await send('Page.bringToFront');
        for (const type of ['mousePressed', 'mouseReleased'])
          await send('Input.dispatchMouseEvent', { type, x, y, button: 'left', clickCount: 1 });
      },
      async type(text) {
        await send('Input.insertText', { text });
      },
      async key(key, code = key) {
        for (const type of ['keyDown', 'keyUp'])
          await send('Input.dispatchKeyEvent', {
            type,
            key,
            code,
            windowsVirtualKeyCode: key === 'Enter' ? 13 : key === 'Escape' ? 27 : 0,
            ...(type === 'keyDown' && key === 'Enter' ? { text: '\r' } : {}),
          });
      },
      async screenshot(file) {
        const { data } = await send('Page.captureScreenshot', { format: 'webp', quality: 95 });
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, Buffer.from(data, 'base64'));
      },
      async close() {
        try {
          await cdp.send('Target.closeTarget', { targetId });
        } catch {}
      },
    };
    return page;
  }

  return { openPage, close };
}
