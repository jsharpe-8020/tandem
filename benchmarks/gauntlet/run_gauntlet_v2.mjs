import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const tandemBin = path.join(process.env.HOME, ".gemini/config/plugins/computer-use/bin/tandem");
const proc = spawn(tandemBin, ["--profile", "full"], {
  env: { ...process.env, TANDEM_DIRECT_AE: "1" },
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

function rpc(method, params, timeoutMs = 45000) {
  const id = nextId++;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`RPC timeout: ${method}`));
    }, timeoutMs);
    pending.set(id, (msg) => {
      clearTimeout(timer);
      resolve(msg);
    });
    proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
  });
}

async function callTool(name, args, timeoutMs = 45000) {
  const t0 = performance.now();
  const resp = await rpc("tools/call", { name, arguments: args }, timeoutMs);
  const wallMs = Number((performance.now() - t0).toFixed(2));
  const text = resp?.result?.content?.[0]?.text || "{}";
  let payload = {};
  try { payload = JSON.parse(text); } catch { payload = { raw: text }; }
  return { wallMs, payload, isError: !!resp?.result?.isError };
}

const CL_SEARCH_JS = `(() => {
  const txt = (document.body?.innerText || '').slice(0, 4000);
  const hasCaptcha = /captcha|verify you are human|unusual traffic|blocked/i.test(txt) && document.querySelectorAll('a[href*="/view/d/"], a.posting-title, li.cl-search-result').length === 0;
  const seen = new Set();
  const items = [];
  const cards = document.querySelectorAll('li.cl-static-search-result, li.cl-search-result, .cl-search-result, div.result-node');
  for (const c of cards) {
    const a = c.querySelector('a[href*="/view/d/"], a.posting-title, a[href*=".html"]');
    if (!a) continue;
    const href = a.href || '';
    if (!href || seen.has(href) || !/\\/(view\\/d\\/|\\w+\\/cto\\/d\\/|\\w+\\/ctd\\/d\\/)/.test(href)) continue;
    seen.add(href);
    const title = (c.querySelector('.titlestring, .posting-title, .label')?.innerText || a.innerText || '').replace(/\\s+/g, ' ').trim();
    const price = (c.querySelector('.priceinfo, .result-price')?.innerText || '').trim();
    const meta = (c.querySelector('.meta, .result-meta')?.innerText || c.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 220);
    items.push({ title: title.slice(0, 160), price, meta, href });
  }
  if (!items.length) {
    for (const a of document.querySelectorAll('a[href*="/view/d/"], a[href*="/cto/d/"], a[href*="/ctd/d/"]')) {
      const href = a.href || '';
      if (!href || seen.has(href)) continue;
      seen.add(href);
      const card = a.closest('li, article, div') || a.parentElement;
      const text = (card?.innerText || a.innerText || '').replace(/\\s+/g, ' ').trim().slice(0, 240);
      if (text.length < 5) continue;
      const pm = text.match(/\\$[\\d,]+/);
      items.push({ title: (a.innerText || text).replace(/\\s+/g, ' ').trim().slice(0, 160), price: pm ? pm[0] : '', meta: text, href });
    }
  }
  return JSON.stringify({
    url: location.href,
    title: document.title,
    hasCaptcha,
    totalLinks: document.querySelectorAll('a').length,
    count: items.length,
    items: items.slice(0, 60)
  });
})()`;

const CL_DETAIL_JS = `(() => {
  const title = (document.querySelector('#titletextonly, h1 .postingtitletext, h1')?.innerText || '').replace(/\\s+/g, ' ').trim();
  const price = (document.querySelector('.price, .postingtitletext .price')?.innerText || '').trim();
  const city = (document.querySelector('.postingtitletext small, [class*="location"]')?.innerText || '').replace(/[()]/g, '').trim();
  const attrs = [...document.querySelectorAll('.attrgroup span, .attrgroup .attr')].map(s => (s.innerText || '').replace(/\\s+/g, ' ').trim()).filter(Boolean).slice(0, 30);
  const body = (document.querySelector('#postingbody')?.innerText || '').replace(/QR Code Link to This Post/gi, '').replace(/\\s+/g, ' ').trim().slice(0, 2400);
  const timeEl = document.querySelector('time.date, .postinginfo time');
  const posted = timeEl ? (timeEl.getAttribute('datetime') || timeEl.innerText || '').trim() : '';
  const hasCaptcha = /captcha|verify you are human|unusual traffic/i.test((document.body?.innerText || '').slice(0, 2000)) && !title;
  return JSON.stringify({ url: location.href, title, price, city, posted, attrs, body, hasCaptcha });
})()`;

function postIdFromHref(href) {
  const m = String(href || "").match(/\/([A-Za-z0-9]{8,})\b(?:\.html)?(?:\?|$)/);
  return m ? m[1] : String(href || "").split("?")[0];
}

function scoreCandidate(text) {
  const t = String(text || "").toLowerCase();
  const hasYear = /\b(1995|1996|1997|'95|'96|'97|95|96|97)\b/.test(t);
  const isF350 = /\bf[-\s]?350\b/.test(t);
  const isPartOrWanted = /\b(wanted|wtb|parting out|parts only|bumper|tailgate|bedliner|headlights|wheels|tires|shell|camper shell|engine only|transmission only|axle|seat|door|fender|grille|floor mats|service manual)\b/.test(t) && !/\b(miles|clean title|runs|drives|odometer)\b/.test(t);
  const has73 = /\b(7\.3l?|7\.3\s*power\s*stroke|power\s*stroke|powerstroke|diesel|turbo\s*diesel|obs)\b/.test(t);
  const has4x4 = /\b(4x4|4wd|4\s*wd|four wheel drive|4x4\s*xlt|4x4\s*xl)\b/.test(t);
  const hasLongBed = /\b(long\s*bed|longbed|8\s*ft|8'\s*bed|8-ft|8\s*foot|lwb|crew\s*cab\s*long)\b/.test(t);
  const isShortBed = /\b(short\s*bed|shortbed|6\.5\s*ft|6\.75\s*ft)\b/.test(t);
  let score = 0;
  if (hasYear) score += 2;
  if (isF350) score += 3;
  if (has73) score += 4;
  if (has4x4) score += 4;
  if (hasLongBed) score += 4;
  if (isShortBed) score -= 5;
  if (isPartOrWanted) score -= 10;
  return { score, hasYear, isF350, has73, has4x4, hasLongBed, isShortBed, isPartOrWanted };
}

const report = {
  timestamp: new Date().toISOString(),
  regressions: {
    prime_sports: null,
    craigslist_tacoma: null,
  },
  f350_sunbelt: {
    metros_searched: [],
    metro_stats: [],
    raw_unique_count: 0,
    detail_checked_count: 0,
    confirmed_matches: [],
    partial_candidates: [],
    captchas_hit: [],
  },
  release: null,
};

try {
  await rpc("initialize", {
    protocolVersion: "2024-11-05",
    capabilities: {},
    clientInfo: { name: "tandem-gauntlet-v2", version: "2.0" },
  });

  // CHECK 1: Prime Sports regression (extract_page clean:true + direct_ae close_tab)
  const nt = await callTool("cu_chrome", {
    action: "new_tab",
    url: "https://www.amazon.com/gp/video/detail/B0HN4Y8LLX",
    background: true,
    ephemeral: true,
    wait_ready: true,
    timeout_ms: 12000,
  });
  const tid = nt.payload.tab_id;
  let ext = null;
  let closeRes = null;
  if (tid) {
    ext = await callTool("cu_chrome", {
      action: "extract_page",
      tab_id: tid,
      clean: true,
    });
    closeRes = await callTool("cu_chrome", {
      action: "close_tab",
      tab_id: tid,
    });
  }
  report.regressions.prime_sports = {
    new_tab_ms: nt.payload.timing_ms?.total ?? nt.wallMs,
    new_tab_ok: !!nt.payload.ok,
    extract_ok: !!ext?.payload?.ok,
    extract_backend: ext?.payload?.backend || "",
    extract_ms: ext?.payload?.timing_ms?.total ?? ext?.wallMs ?? 0,
    h1: ext?.payload?.h1 || "",
    og_title: ext?.payload?.og_title || "",
    title: ext?.payload?.title || "",
    hidden_nodes_stripped: ext?.payload?.hidden_nodes_stripped ?? 0,
    rufus_blocked: !/chat history/i.test(String(ext?.payload?.h1 || "")),
    text_sample: String(ext?.payload?.text || "").slice(0, 220),
    close_ok: !!closeRes?.payload?.ok,
    close_closed: !!closeRes?.payload?.closed,
    close_backend: closeRes?.payload?.backend || "",
    close_ms: closeRes?.payload?.timing_ms?.total ?? closeRes?.wallMs ?? 0,
    close_reason: closeRes?.payload?.reason || "",
  };
  console.log("CHECK1_PRIME:", JSON.stringify(report.regressions.prime_sports));

  // CHECK 2: Craigslist Tacoma regression via first-class headless_scrape
  const tac = await callTool("cu_chrome", {
    action: "headless_scrape",
    url: "https://sfbay.craigslist.org/search/cta?query=tacoma",
    capture_network: true,
    timeout_ms: 8000,
    js: CL_SEARCH_JS,
  });
  const tacRes = tac.payload.result || {};
  const tacNet = tac.payload.network_responses || [];
  const hasSapi = tacNet.some((r) => String(r.url || "").includes("sapi.craigslist.org"));
  report.regressions.craigslist_tacoma = {
    ok: !!tac.payload.ok,
    backend: tac.payload.backend || "",
    cdp_port: tac.payload.cdp_port || 0,
    cdp_transport_ms: tac.payload.cdp_transport_ms ?? null,
    wall_ms: tac.wallMs,
    timing_ms: tac.payload.timing_ms?.total ?? tac.wallMs,
    has_captcha: !!tacRes.hasCaptcha,
    total_links: tacRes.totalLinks ?? 0,
    count: tacRes.count ?? 0,
    network_response_count: tac.payload.network_response_count ?? tacNet.length,
    captured_sapi_craigslist: hasSapi,
    sapi_urls: tacNet.filter((r) => String(r.url || "").includes("sapi.craigslist.org")).map((r) => r.url).slice(0, 5),
    sample_titles: (tacRes.items || []).slice(0, 5).map((i) => ({ title: i.title, price: i.price })),
  };
  console.log("CHECK2_TACOMA:", JSON.stringify(report.regressions.craigslist_tacoma));

  // CHECK 3: 12-city Sun Belt rust-free 1995-97 F-350 longbed 4x4 7.3L hunt
  const metros = [
    { id: "phoenix", label: "Phoenix, AZ" },
    { id: "losangeles", label: "Los Angeles, CA" },
    { id: "sfbay", label: "SF Bay Area, CA" },
    { id: "sacramento", label: "Sacramento, CA" },
    { id: "sandiego", label: "San Diego, CA" },
    { id: "dallas", label: "Dallas-Fort Worth, TX" },
    { id: "houston", label: "Houston, TX" },
    { id: "austin", label: "Austin, TX" },
    { id: "sanantonio", label: "San Antonio, TX" },
    { id: "tampa", label: "Tampa Bay, FL" },
    { id: "atlanta", label: "Atlanta, GA" },
    { id: "lasvegas", label: "Las Vegas, NV" },
  ];
  report.f350_sunbelt.metros_searched = metros.map((m) => m.id);

  const byId = new Map();
  for (const m of metros) {
    const searchURL = `https://${m.id}.craigslist.org/search/cta?query=f-350%7Cf350&min_auto_year=1995&max_auto_year=1997`;
    let sr = await callTool("cu_chrome", {
      action: "headless_scrape",
      url: searchURL,
      capture_network: false,
      timeout_ms: 8000,
      js: CL_SEARCH_JS,
    });
    let res = sr.payload.result || {};
    if (!sr.isError && !res.hasCaptcha && (res.count || 0) === 0) {
      // Fallback without pipe operator in case regional CL search prefers simple term
      const altURL = `https://${m.id}.craigslist.org/search/cta?query=f350&min_auto_year=1995&max_auto_year=1997`;
      const sr2 = await callTool("cu_chrome", {
        action: "headless_scrape",
        url: altURL,
        capture_network: false,
        timeout_ms: 8000,
        js: CL_SEARCH_JS,
      });
      if (!sr2.isError) {
        sr = sr2;
        res = sr2.payload.result || {};
      }
    }
    if (res.hasCaptcha) {
      report.f350_sunbelt.captchas_hit.push(m.id);
    }
    const items = res.items || [];
    for (const it of items) {
      const pid = postIdFromHref(it.href);
      const sig = `${it.title} ${it.meta}`;
      const sc = scoreCandidate(sig);
      if (!sc.isF350 || sc.isPartOrWanted) continue;
      if (!byId.has(pid)) {
        byId.set(pid, {
          id: pid,
          metro: m.id,
          metro_label: m.label,
          ...it,
          search_score: sc,
        });
      }
    }
    report.f350_sunbelt.metro_stats.push({
      metro: m.id,
      ok: !!sr.payload.ok,
      backend: sr.payload.backend || "",
      cdp_transport_ms: sr.payload.cdp_transport_ms ?? null,
      wall_ms: sr.wallMs,
      has_captcha: !!res.hasCaptcha,
      raw_count: items.length,
    });
    console.log(`METRO ${m.id}: ok=${!!sr.payload.ok} raw=${items.length} eval_ms=${sr.payload.cdp_transport_ms} wall=${sr.wallMs} captcha=${!!res.hasCaptcha}`);
  }

  const allCandidates = [...byId.values()].sort((a, b) => b.search_score.score - a.search_score.score);
  report.f350_sunbelt.raw_unique_count = allCandidates.length;

  // Verify top 12 candidates on their actual listing detail pages
  const toCheck = allCandidates.slice(0, 12);
  for (const c of toCheck) {
    const dr = await callTool("cu_chrome", {
      action: "headless_scrape",
      url: c.href,
      capture_network: false,
      timeout_ms: 8000,
      js: CL_DETAIL_JS,
    });
    const d = dr.payload.result || {};
    if (d.hasCaptcha) {
      report.f350_sunbelt.captchas_hit.push(`detail:${c.id}`);
      continue;
    }
    const fullText = `${d.title || c.title} ${(d.attrs || []).join(" ")} ${d.body || ""}`;
    const sc = scoreCandidate(fullText);
    const mileMatch = fullText.match(/odometer[:\s]+([\d,]+)|([\d,]{4,7})\s*(?:miles|mi\b|orig\s*mi)/i);
    const mileage = mileMatch ? (mileMatch[1] || mileMatch[2]) : "";
    const entry = {
      id: c.id,
      metro: c.metro_label,
      url: d.url || c.href,
      title: d.title || c.title,
      price: d.price || c.price,
      city: d.city || c.metro_label,
      posted: d.posted || "",
      mileage,
      attrs: d.attrs || [],
      verified: sc,
      snippet: String(d.body || "").slice(0, 260),
    };
    if (sc.isF350 && sc.hasYear && sc.has73 && sc.has4x4 && sc.hasLongBed && !sc.isShortBed && !sc.isPartOrWanted) {
      report.f350_sunbelt.confirmed_matches.push(entry);
    } else if (sc.isF350 && !sc.isPartOrWanted) {
      report.f350_sunbelt.partial_candidates.push(entry);
    }
  }
  report.f350_sunbelt.detail_checked_count = toCheck.length;
  // Also keep remaining unchecked F-350 candidates for visibility
  for (const c of allCandidates.slice(12, 25)) {
    report.f350_sunbelt.partial_candidates.push({
      id: c.id,
      metro: c.metro_label,
      url: c.href,
      title: c.title,
      price: c.price,
      city: c.metro_label,
      posted: "",
      mileage: "",
      attrs: [],
      verified: c.search_score,
      unchecked: true,
      snippet: String(c.meta || "").slice(0, 200),
    });
  }

  const outPath = "/Users/johnsharpe/Work/tandem/benchmarks/gauntlet/f350_sunbelt_2026-12-29.json";
  fs.writeFileSync(outPath, JSON.stringify(report, null, 2));
  console.log("DONE:", JSON.stringify({
    prime_rufus_blocked: report.regressions.prime_sports.rufus_blocked,
    prime_h1: report.regressions.prime_sports.h1,
    prime_extract_ms: report.regressions.prime_sports.extract_ms,
    prime_close_backend: report.regressions.prime_sports.close_backend,
    prime_close_ms: report.regressions.prime_sports.close_ms,
    tacoma_backend: report.regressions.craigslist_tacoma.backend,
    tacoma_cdp_ms: report.regressions.craigslist_tacoma.cdp_transport_ms,
    tacoma_count: report.regressions.craigslist_tacoma.count,
    tacoma_sapi: report.regressions.craigslist_tacoma.captured_sapi_craigslist,
    f350_unique: report.f350_sunbelt.raw_unique_count,
    f350_detail_checked: report.f350_sunbelt.detail_checked_count,
    f350_confirmed: report.f350_sunbelt.confirmed_matches.length,
    f350_partial: report.f350_sunbelt.partial_candidates.length,
    captchas_hit: report.f350_sunbelt.captchas_hit,
  }, null, 2));
} finally {
  try {
    const rel = await callTool("cu_release", { close_chrome: true, reason: "gauntlet_v2_done" }, 15000);
    report.release = rel.payload;
  } catch {}
  proc.kill("SIGTERM");
}
