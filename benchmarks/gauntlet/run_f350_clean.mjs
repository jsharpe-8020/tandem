import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const bin = path.join(process.env.HOME, ".gemini/config/plugins/computer-use/bin/tandem");
const proc = spawn(bin, ["--profile", "full"], { stdio: ["pipe", "pipe", "pipe"] });
let buf = "", id = 1;
const pend = new Map();
proc.stdout.on("data", (c) => {
  buf += c.toString("utf8");
  let i;
  while ((i = buf.indexOf("\n")) >= 0) {
    const l = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
    if (!l) continue;
    try { const m = JSON.parse(l); if (m.id && pend.has(m.id)) { pend.get(m.id)(m); pend.delete(m.id); } } catch {}
  }
});
const rpc = (method, params) => new Promise((res, rej) => {
  const k = id++; const t = setTimeout(() => { pend.delete(k); rej(new Error("timeout")); }, 35000);
  pend.set(k, (m) => { clearTimeout(t); res(m); });
  proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: k, method, params }) + "\n");
});
const call = async (name, args) => {
  const r = await rpc("tools/call", { name, arguments: args });
  try { return JSON.parse(r?.result?.content?.[0]?.text || "{}"); } catch { return { raw: r?.result?.content?.[0]?.text }; }
};

const SEARCH_JS = `(() => {
  const out = [];
  const seen = new Set();
  const cards = document.querySelectorAll('li.cl-static-search-result, li.cl-search-result, .cl-search-result, div.result-node');
  for (const c of cards) {
    const a = c.querySelector('a.posting-title, a.titlestring, a[href*="/view/d/"], a[href*=".html"]');
    if (!a) continue;
    const href = a.href || '';
    if (!href || seen.has(href) || !/\\/(view\\/d\\/|cto\\/d\\/|ctd\\/d\\/)/.test(href)) continue;
    seen.add(href);
    const title = (c.querySelector('.titlestring, .posting-title, .label')?.innerText || c.innerText || '').replace(/\\s+/g, ' ').trim();
    const price = (c.querySelector('.priceinfo, .result-price')?.innerText || (c.innerText.match(/\\$[\\d,]+/) || [''])[0]).trim();
    const meta = (c.querySelector('.meta, .result-meta')?.innerText || c.innerText || '').replace(/\\s+/g, ' ').trim();
    out.push({ title: title.slice(0, 160), price, meta: meta.slice(0, 220), href });
  }
  return JSON.stringify({ items: out.slice(0, 60) });
})()`;

const DETAIL_JS = `(() => {
  const title = (document.querySelector('#titletextonly, h1 .postingtitletext, h1')?.innerText || '').replace(/\\s+/g, ' ').trim();
  const price = (document.querySelector('.price, .postingtitletext .price')?.innerText || '').trim();
  const attrs = [...document.querySelectorAll('.attrgroup span, .attrgroup .attr')].map(s => (s.innerText || '').replace(/\\s+/g, ' ').trim()).filter(Boolean);
  const body = (document.querySelector('#postingbody')?.innerText || '').replace(/QR Code Link to This Post/gi, '').replace(/\\s+/g, ' ').trim().slice(0, 2600);
  const posted = document.querySelector('time.date')?.getAttribute('datetime') || '';
  return JSON.stringify({ url: location.href, title, price, posted, attrs: attrs.slice(0, 35), body });
})()`;

try {
  await rpc("initialize", { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "f350-dedup", version: "1.0" } });
  const metros = ["phoenix","losangeles","sfbay","sacramento","sandiego","dallas","houston","austin","sanantonio","tampa","atlanta","lasvegas"];
  const unique = new Map();
  let sampleLogged = 0;
  for (const m of metros) {
    const url = `https://${m}.craigslist.org/search/cta?query=f350+7.3&min_auto_year=1995&max_auto_year=1997`;
    const sr = await call("cu_chrome", { action: "headless_scrape", url, capture_network: false, timeout_ms: 8000, js: SEARCH_JS });
    const items = sr?.result?.items || [];
    console.log(`M ${m}: ok=${!!sr.ok} raw=${items.length} eval_ms=${sr.cdp_transport_ms}`);
    if (sampleLogged < 2 && items.length) {
      sampleLogged++;
      console.log("  SAMPLE:", JSON.stringify(items.slice(0, 5).map(x => ({ t: x.title.slice(0, 90), p: x.price, m: x.meta.slice(0, 90) }))));
    }
    for (const it of items) {
      const s = (it.title + " " + it.meta).toLowerCase();
      if (/jordan motorsports|parting out|parts only|wanted|wtb/.test(s)) continue;
      if (/\bf-?250\b/.test(s) && !/\b199[567]\s+ford\s+f-?350\b/.test(s) && !/\b199[567]\s+f-?350\b/.test(s)) continue;
      if (!/\bf[-\s]?350\b/.test(s)) continue;
      const fp = (it.price + "|" + it.title.toLowerCase().replace(/[^a-z0-9]/g, "").slice(0, 42));
      if (!unique.has(fp)) unique.set(fp, { metro: m, ...it });
    }
  }
  const list = [...unique.values()];
  console.log(`UNIQUE GENUINE F-350 CANDIDATES: ${list.length}`);
  const details = [];
  const seenVins = new Set();
  for (const c of list.slice(0, 20)) {
    const dr = await call("cu_chrome", { action: "headless_scrape", url: c.href, capture_network: false, timeout_ms: 8000, js: DETAIL_JS });
    const d = dr?.result || {};
    const attrJoined = (d.attrs || []).join(" | ");
    const full = `${d.title || c.title} ${attrJoined} ${d.body || ""}`.toLowerCase();
    if (/jordan motorsports/.test(full)) continue;
    if (/\b199[567]\s+ford\s+f-?250\b/.test(full) && !/\b199[567]\s+ford\s+f-?350\b/.test(full)) continue;
    const vm = (attrJoined + " " + (d.body || "")).match(/\b([12345]FT[A-Z0-9]{14})\b/);
    const vin = vm ? vm[1] : "";
    if (vin && seenVins.has(vin)) continue;
    if (vin) seenVins.add(vin);
    const is73 = /\b(7\.3|power\s*stroke|powerstroke)\b/.test(full);
    const is4x4 = /\b(4x4|4wd|4-wheel|four wheel)\b/.test(full);
    const isLong = /\b(long\s*bed|longbed|8\s*ft|8-foot|8\s*foot|lwb)\b/.test(full);
    const isShort = /\b(short\s*bed|shortbed|6\.5\s*ft|6\.75\s*ft)\b/.test(full);
    const isDually = /\b(dually|drw|dual rear)\b/.test(full);
    const mm = full.match(/odometer[:\s]+([\d,]+)|([\d,]{4,7})\s*(?:miles|mi\b|orig)/i);
    const tx = /\b(manual|5[\s-]*speed|zf5|zf-5)\b/.test(full) ? "Manual" : (/\bautomatic|auto\b/.test(full) ? "Auto" : "?");
    const cab = /\bcrew\s*cab\b/.test(full) ? "Crew" : (/\bextended|ext\s*cab|super\s*cab\b/.test(full) ? "Ext" : (/\bsingle\s*cab|reg\s*cab|regular\s*cab\b/.test(full) ? "Single" : "?"));
    details.push({
      metro: c.metro, title: d.title || c.title, price: d.price || c.price,
      mileage: mm ? (mm[1] || mm[2]) : "", vin, cab, tx, isDually,
      is73, is4x4, isLong, isShort, posted: d.posted || "",
      url: d.url || c.href,
      attr_head: [...new Set((d.attrs || []).filter(x => /199[567]\s+ford|vin:|drive:|fuel:|odometer:|transmission:|title status:/i.test(x)))],
      snippet: (d.body || "").slice(0, 260),
    });
  }
  fs.writeFileSync("/Users/johnsharpe/Work/tandem/benchmarks/gauntlet/f350_sunbelt_clean_2026-12-29.json", JSON.stringify({ unique_count: list.length, details }, null, 2));
  for (const d of details) {
    console.log(`[${d.metro}] ${d.price} | ${d.mileage || "?"} mi | ${d.cab}/${d.tx}${d.isDually ? "/DRW" : "/SRW"} | 7.3=${d.is73} 4x4=${d.is4x4} LB=${d.isLong} SB=${d.isShort} | ${d.title}\n  ${d.url}\n  attrs: ${d.attr_head.slice(0, 7).join(" | ")}`);
  }
} finally {
  await call("cu_release", { close_chrome: true, reason: "f350_clean_done" });
  proc.kill("SIGTERM");
}
