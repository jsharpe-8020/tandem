import { spawn, execFileSync } from "node:child_process";
import http from "node:http";
import fs from "node:fs";

const CHROME_BIN = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const PORT = 9223;
const PROFILE = `/private/tmp/tandem-gauntlet-${process.pid}`;
fs.mkdirSync(PROFILE, { recursive: true, mode: 0o700 });

// Build deterministic 150-item SPA replay HTML fixture (zero network jitter)
const cardsHtml = Array.from({ length: 150 }, (_, i) =>
  `<article class="card" data-id="${i}"><a href="#item-${i}" aria-label="Listing ${i}"><h3>202${i % 6} Toyota Tacoma ${i}</h3></a><span class="price">$${(18000 + i * 250).toLocaleString()}</span><button type="button">Save ${i}</button></article>`
).join("\n");
const replayHtml = `<!doctype html><html><head><title>Tandem Replay Fixture (150 listings)</title></head><body><h1>Replay Marketplace</h1><input type="search" placeholder="Search"><div id="grid">${cardsHtml}</div><script>fetch('/api/schedule.json').then(r=>r.json()).then(d=>{window.__schedule=d;});</script></body></html>`;
const replayJson = JSON.stringify({
  generated: "2026-12-29",
  events: Array.from({ length: 30 }, (_, i) => ({ day: i + 1, title: `Event ${i + 1}`, live: i === 0 })),
});

const srv = http.createServer((req, res) => {
  if (req.url === "/api/schedule.json") {
    res.writeHead(200, { "Content-Type": "application/json" });
    res.end(replayJson);
  } else {
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
    res.end(replayHtml);
  }
});
await new Promise((r) => srv.listen(0, "127.0.0.1", r));
const srvPort = srv.address().port;
const replayUrl = `http://127.0.0.1:${srvPort}/`;

const chrome = spawn(CHROME_BIN, [
  "--headless=new",
  `--remote-debugging-port=${PORT}`,
  `--user-data-dir=${PROFILE}`,
  "--no-first-run",
  "--no-default-browser-check",
  "--disable-background-networking",
  "--disable-sync",
  "--disable-extensions",
  "--window-size=1440,900",
  replayUrl,
], { stdio: "ignore" });

async function waitCDP() {
  const end = Date.now() + 8000;
  while (Date.now() < end) {
    try {
      const r = await fetch(`http://127.0.0.1:${PORT}/json/list`);
      if (r.ok) {
        const arr = await r.json();
        const page = arr.find((t) => t.type === "page");
        if (page) return page;
      }
    } catch {}
    await new Promise((r) => setTimeout(r, 80));
  }
  throw new Error("Headless Chrome CDP failed to start");
}

function pct(arr, p) {
  const s = [...arr].sort((a, b) => a - b);
  return Number(s[Math.min(s.length - 1, Math.max(0, Math.round((p / 100) * (s.length - 1))))].toFixed(3));
}

class SimpleCDP {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl);
    this.nextId = 1;
    this.pending = new Map();
    this.responses = [];
  }
  async open() {
    await new Promise((res, rej) => {
      this.ws.addEventListener("open", res, { once: true });
      this.ws.addEventListener("error", rej, { once: true });
    });
    this.ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(String(ev.data));
      if (msg.id && this.pending.has(msg.id)) {
        this.pending.get(msg.id)(msg);
        this.pending.delete(msg.id);
      } else if (msg.method === "Network.responseReceived") {
        const r = msg.params?.response || {};
        this.responses.push({ requestId: msg.params?.requestId, url: r.url || "", status: r.status || 0, mimeType: r.mimeType || "" });
      }
    });
  }
  send(method, params = {}) {
    const id = this.nextId++;
    return new Promise((res, rej) => {
      const t = setTimeout(() => { this.pending.delete(id); rej(new Error(`timeout ${method}`)); }, 12000);
      this.pending.set(id, (msg) => { clearTimeout(t); res(msg); });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }
  close() { this.ws.close(); }
}

const report = { replay: {}, craigslist: {} };
try {
  const target = await waitCDP();
  const wsPath = new URL(target.webSocketDebuggerUrl).pathname;

  // Give replay page 300ms to finish fetch('/api/schedule.json')
  await new Promise((r) => setTimeout(r, 300));

  // Round 3a: Exact C++17 cdp_ws.cpp benchmark on deterministic 150-item replay fixture
  const cppReplayRaw = execFileSync("/tmp/cdp_bench", [String(PORT), wsPath, "replay_cpp", "50"], { encoding: "utf8" }).trim();
  report.replay.cpp = JSON.parse(cppReplayRaw);

  // Round 3b: JS/Node WebSocket comparison + Network.getResponseBody proof
  const cdp = new SimpleCDP(target.webSocketDebuggerUrl);
  await cdp.open();
  await cdp.send("Runtime.enable");
  await cdp.send("Network.enable");
  await cdp.send("Page.enable");
  // Navigate once to capture /api/schedule.json via Network.getResponseBody
  cdp.responses = [];
  await cdp.send("Page.navigate", { url: replayUrl });
  await new Promise((r) => setTimeout(r, 400));
  const jsonResp = cdp.responses.find((r) => r.url.includes("/api/schedule.json"));
  let netBodyOk = false;
  let netBodyBytes = 0;
  if (jsonResp?.requestId) {
    const t0 = performance.now();
    const gb = await cdp.send("Network.getResponseBody", { requestId: jsonResp.requestId });
    const bodyMs = performance.now() - t0;
    const body = gb?.result?.body || "";
    netBodyOk = body.includes('"events"');
    netBodyBytes = body.length;
    report.replay.network_get_response_body = { ok: netBodyOk, bytes: netBodyBytes, ms: Number(bodyMs.toFixed(3)) };
  }

  const nodeEvalMs = [];
  for (let i = 0; i < 50; i++) {
    const t0 = performance.now();
    await cdp.send("Runtime.evaluate", { expression: "JSON.stringify({ok:true,n:document.querySelectorAll('a').length,t:document.title.length})", returnByValue: true });
    nodeEvalMs.push(performance.now() - t0);
  }
  report.replay.node_ws = { eval_n: 50, eval_p50_ms: pct(nodeEvalMs, 50), eval_p90_ms: pct(nodeEvalMs, 90), eval_min_ms: Number(Math.min(...nodeEvalMs).toFixed(3)) };

  // Round 2: Craigslist SF Bay Area public search (read-only, zero auth/CAPTCHA bypass!)
  cdp.responses = [];
  const clUrl = "https://sfbay.craigslist.org/search/cta?query=tacoma";
  const tNav0 = performance.now();
  await cdp.send("Page.navigate", { url: clUrl });
  await new Promise((r) => setTimeout(r, 2500));
  const navWallMs = performance.now() - tNav0;

  const clEval = await cdp.send("Runtime.evaluate", {
    expression: `(() => {
      const title = document.title;
      const body = (document.body?.innerText || '');
      const hasCaptcha = /captcha|verify you are human|blocked|robot/i.test(title + ' ' + body.slice(0, 1200));
      const nodes = [...document.querySelectorAll('li.cl-static-search-result, .cl-search-result, a.titlestring, a.posting-title')];
      const items = [];
      const seen = new Set();
      for (const el of nodes) {
        const a = el.tagName === 'A' ? el : el.querySelector('a');
        if (!a) continue;
        const href = a.href || '';
        if (seen.has(href)) continue;
        seen.add(href);
        const text = (el.innerText || a.innerText || '').replace(/\\s+/g,' ').trim();
        if (text.length < 4) continue;
        items.push({ text: text.slice(0, 140), href: href.split('?')[0] });
        if (items.length >= 25) break;
      }
      const totalLinks = document.querySelectorAll('a').length;
      return JSON.stringify({ url: location.href, title, hasCaptcha, totalLinks, count: items.length, items });
    })()`,
    returnByValue: true,
  });
  const clData = JSON.parse(clEval?.result?.result?.value || "{}");
  const clNetCount = cdp.responses.length;
  const clJsonResps = cdp.responses.filter((r) => r.mimeType.includes("json")).slice(0, 5);
  cdp.close();

  // Also benchmark C++17 cdp_ws.cpp directly on the live Craigslist DOM (if not blocked)
  const cppClRaw = execFileSync("/tmp/cdp_bench", [String(PORT), wsPath, "craigslist_cpp", "20"], { encoding: "utf8" }).trim();
  report.craigslist = {
    nav_wait_ms: Number(navWallMs.toFixed(1)),
    url: clData.url,
    title: clData.title,
    hasCaptcha: !!clData.hasCaptcha,
    totalLinks: clData.totalLinks || 0,
    count: clData.count || 0,
    network_responses_captured: clNetCount,
    json_responses: clJsonResps.map((r) => ({ status: r.status, url: r.url.split("?")[0] })),
    sample: (clData.items || []).slice(0, 10),
    cpp_bench: JSON.parse(cppClRaw),
  };

  fs.writeFileSync("/Users/johnsharpe/Work/tandem/benchmarks/gauntlet/round2_3_cdp_report.json", JSON.stringify(report, null, 2));
  console.log(JSON.stringify(report, null, 2));
} finally {
  chrome.kill("SIGTERM");
  srv.close();
  try { fs.rmSync(PROFILE, { recursive: true, force: true }); } catch {}
}
