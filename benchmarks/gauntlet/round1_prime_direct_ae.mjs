import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const mode = process.argv[2] || "direct_ae"; // "direct_ae" | "osa_worker"
const env = { ...process.env };
if (mode === "osa_worker") env.TANDEM_DIRECT_AE = "0";
else env.TANDEM_DIRECT_AE = "1";

const proc = spawn(path.join(process.env.HOME, ".gemini/config/plugins/computer-use/bin/tandem"), ["--profile", "full"], {
  env,
  stdio: ["pipe", "pipe", "pipe"],
});

let buf = "";
let nextId = 1;
const pending = new Map();
proc.stdout.on("data", (chunk) => {
  buf += chunk.toString("utf8");
  let idx;
  while ((idx = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, idx).trim();
    buf = buf.slice(idx + 1);
    if (!line) continue;
    try {
      const msg = JSON.parse(line);
      if (msg.id && pending.has(msg.id)) {
        pending.get(msg.id)(msg);
        pending.delete(msg.id);
      }
    } catch {}
  }
});

function rpc(method, params) {
  const id = nextId++;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => { pending.delete(id); reject(new Error(`RPC timeout: ${method}`)); }, 60000);
    pending.set(id, (msg) => { clearTimeout(timer); resolve(msg); });
    proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
  });
}

async function callTool(name, args) {
  const t0 = performance.now();
  const resp = await rpc("tools/call", { name, arguments: args });
  const wallMs = performance.now() - t0;
  const text = resp?.result?.content?.[0]?.text || "{}";
  let payload = {};
  try { payload = JSON.parse(text); } catch { payload = { raw: text }; }
  return { wallMs, payload, isError: !!resp?.result?.isError };
}

function pct(arr, p) {
  if (!arr.length) return 0;
  const s = [...arr].sort((a, b) => a - b);
  const idx = Math.min(s.length - 1, Math.max(0, Math.round((p / 100) * (s.length - 1))));
  return Number(s[idx].toFixed(2));
}

try {
  await rpc("initialize", {
    protocolVersion: "2024-11-05",
    capabilities: {},
    clientInfo: { name: "tandem-gauntlet", version: "1.0" },
  });

  // 1. tabs benchmark (5 iterations)
  const tabsMs = [];
  let tabsBackend = "";
  let firstTabs = null;
  for (let i = 0; i < 5; i++) {
    const r = await callTool("cu_chrome", { action: "tabs" });
    if (!firstTabs) firstTabs = r.payload;
    tabsBackend = r.payload.backend || tabsBackend;
    tabsMs.push(r.payload.timing_ms?.total ?? r.wallMs);
  }

  // 2. eval benchmark on existing non-restricted tab (20 iterations, zero new tabs!)
  const probeTab = (firstTabs?.tabs || []).find((t) => !t.restricted && /^https:\/\//.test(t.url));
  if (!probeTab) throw new Error("No accessible tab for eval bench");
  const evalMs = [];
  let evalBackend = "";
  for (let i = 0; i < 20; i++) {
    const r = await callTool("cu_chrome", {
      action: "eval",
      tab_id: probeTab.tab_id,
      js: "JSON.stringify({ok:true, titleLen:document.title.length, links:document.querySelectorAll('a').length})",
    });
    evalBackend = r.payload.backend || evalBackend;
    evalMs.push(r.payload.timing_ms?.total ?? r.wallMs);
  }

  // 3. Extract Prime Sports live + upcoming details only in direct_ae mode
  let primeReport = null;
  if (mode === "direct_ae") {
    const nt = await callTool("cu_chrome", {
      action: "new_tab",
      url: "https://www.amazon.com/gp/video/sports",
      background: true,
      ephemeral: true,
      wait_ready: true,
      timeout_ms: 12000,
    });
    const tid = nt.payload.tab_id;
    // Also fetch NFL/NBA/NHL/CFB upcoming game detail pages for exact dates/times (top 14 games with missing dates!)
    const prevHubs = JSON.parse(fs.readFileSync("/Users/johnsharpe/Work/tandem/benchmarks/gauntlet/prime_sports_2026-12-29_osa_hubs.json", "utf8"));
    const needDate = [];
    const seenIds = new Set();
    for (const [league, obj] of Object.entries(prevHubs.results || {})) {
      if (league === "ufc") continue;
      for (const it of obj.items || []) {
        if (seenIds.has(it.id)) continue;
        if (!/UPCOMING/i.test(it.text)) continue;
        if (/Mind the Game|Undercovers|NFL Today/i.test(it.text)) continue;
        seenIds.add(it.id);
        needDate.push({ league, id: it.id, href: it.href, summary: it.text });
      }
    }
    const sampleToResolve = needDate.slice(0, 16);
    const resolved = [];
    const navMsList = [];
    const detEvalMs = [];
    if (tid) {
      for (const g of sampleToResolve) {
        const nav = await callTool("cu_chrome", {
          action: "navigate",
          tab_id: tid,
          url: `https://www.amazon.com${g.href}`,
          wait_ready: true,
          timeout_ms: 10000,
        });
        navMsList.push(nav.payload.timing_ms?.total ?? nav.wallMs);
        const ev = await callTool("cu_chrome", {
          action: "eval",
          tab_id: tid,
          js: `(() => {
            const ogTitle = (document.querySelector('meta[property="og:title"]')?.content || '').trim();
            const ogDesc = (document.querySelector('meta[property="og:description"]')?.content || '').trim();
            const autoTitle = (document.querySelector('[data-automation-id="title"], [data-testid*="title"]')?.innerText || '').trim();
            const mainEl = document.querySelector('main, [role="main"], #main-content, #dv-web-player') || document.body;
            const clone = mainEl.cloneNode(true);
            for (const bad of clone.querySelectorAll('header, nav, footer, [aria-label*="Rufus" i], [id*="rufus" i], [class*="rufus" i], [id*="nav-" i], script, style, noscript')) bad.remove();
            const h1Candidates = [...clone.querySelectorAll('h1, h2')].map(el => (el.innerText || '').trim()).filter(t => t && !/chat history|rufus|skip to|navigation/i.test(t));
            const cleanText = (clone.innerText || '').replace(/\\s+/g, ' ');
            const ldNodes = [...document.querySelectorAll('script[type="application/ld+json"]')].map(s => {
              try { return JSON.parse(s.textContent || '{}'); } catch { return null; }
            }).filter(Boolean);
            const flatLd = ldNodes.flatMap(n => Array.isArray(n) ? n : (n['@graph'] || [n]));
            const ldStart = flatLd.find(n => n.startDate)?.startDate || '';
            const ldName = flatLd.find(n => n.name && !/amazon|prime video/i.test(n.name))?.name || '';
            const timeRe = /(?:Live now|(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)[a-z]*,?\\s+(?:Jan|Feb|Dec)[a-z]*\\.?\\s+\\d{1,2}(?:,?\\s+202\\d)?(?:[,\\s]+(?:at\\s+)?\\d{1,2}(?::\\d{2})?\\s*(?:AM|PM)(?:\\s*(?:PST|PDT|EST|EDT|PT|ET|CT|MT))?)?|(?:January|February|December|Jan|Feb|Dec)\\.?\\s+\\d{1,2}(?:,?\\s+202\\d)?(?:[,\\s]+(?:at\\s+)?\\d{1,2}(?::\\d{2})?\\s*(?:AM|PM)(?:\\s*(?:PST|PDT|EST|EDT|PT|ET|CT|MT))?)?|\\d{1,2}:\\d{2}\\s*(?:AM|PM)\\s*(?:PST|PDT|EST|EDT|PT|ET))/i;
            const whenMatch = (cleanText.match(timeRe) || ogDesc.match(timeRe) || [''])[0];
            const badge = (cleanText.match(/(Included with Prime|Peacock|NBA League Pass|NFL\\+|Paramount\\+|Max|Subscription|Start your [^\\.]{1,40}trial|Watch Live[^\\.]{0,60}|Upcoming[^\\.]{0,40})/i) || [''])[0];
            const title = autoTitle || ldName || ogTitle.replace(/\\s*[-|:]\\s*(Prime Video|Amazon\\.com).*$/i, '').trim() || h1Candidates[0] || document.title.replace(/\\s*[-|:]\\s*(Prime Video|Amazon\\.com).*$/i, '').trim();
            return JSON.stringify({ title: title.slice(0, 140), ogTitle: ogTitle.slice(0, 120), h1: (h1Candidates[0] || '').slice(0, 120), when: (ldStart || whenMatch).slice(0, 80), ldStart: String(ldStart).slice(0, 60), badge: badge.slice(0, 100), jsonLdCount: ldNodes.length, snippet: cleanText.slice(0, 220) });
          })()`,
        });
        detEvalMs.push(ev.payload.timing_ms?.total ?? ev.wallMs);
        let parsed = {};
        try { parsed = JSON.parse(ev.payload.result || "{}"); } catch {}
        resolved.push({ ...g, ...parsed });
      }
    }
    const rel = await callTool("cu_release", { close_chrome: true, reason: "round1_prime_done" });
    primeReport = {
      new_tab_ms: nt.payload.timing_ms?.total ?? nt.wallMs,
      resolved_count: resolved.length,
      nav_p50_ms: pct(navMsList, 50),
      det_eval_p50_ms: pct(detEvalMs, 50),
      release_ok: !!rel.payload.ok,
      games: resolved,
    };
  }

  const out = {
    mode,
    tabs: { backend: tabsBackend, n: tabsMs.length, p50_ms: pct(tabsMs, 50), p90_ms: pct(tabsMs, 90), samples: tabsMs },
    eval: { backend: evalBackend, n: evalMs.length, p50_ms: pct(evalMs, 50), p90_ms: pct(evalMs, 90), min_ms: Math.min(...evalMs), max_ms: Math.max(...evalMs), samples: evalMs },
    prime: primeReport,
  };
  const outPath = `/Users/johnsharpe/Work/tandem/benchmarks/gauntlet/round1_${mode}.json`;
  fs.writeFileSync(outPath, JSON.stringify(out, null, 2));
  console.log(JSON.stringify({ mode, tabs_p50: out.tabs.p50_ms, tabs_backend: tabsBackend, eval_p50: out.eval.p50_ms, eval_p90: out.eval.p90_ms, eval_backend: evalBackend, prime_resolved: primeReport?.resolved_count || 0, prime_det_eval_p50: primeReport?.det_eval_p50_ms, prime_nav_p50: primeReport?.nav_p50_ms, new_tab_ms: primeReport?.new_tab_ms }, null, 2));
} finally {
  proc.kill("SIGTERM");
}
