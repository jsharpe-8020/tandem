#!/usr/bin/env bash
set -euo pipefail
REPO="${1:?usage: bash repro_js_bypasses.sh <repo-root>}"

python3 - "$REPO" <<'PY'
import re, subprocess, sys, json, tempfile, os

repo = sys.argv[1]
cb_path = os.path.join(repo, "Sources/AgyCUCore/ChromeBridge.swift")
with open(cb_path, "r", encoding="utf-8") as f:
    src = f.read()

def extract_triple_quoted(anchor):
    idx = src.index(anchor)
    start = src.index('"""', idx) + 3
    end = src.index('\n        """', start) if '\n        """' in src[start:] else src.index('\n    """', start)
    # Use the closest closing triple quote on its own line
    m = re.search(r'\n[ \t]*"""', src[start:])
    return src[start:start + m.start()]

dom_hash_js = extract_triple_quoted("public static let domHashHelperJS")
dom_snap_js = extract_triple_quoted("public static func domSnapshotScript")
dom_snap_js = dom_snap_js.replace(r"\(clampedMax)", "50").replace(r"\(ChromeBridge.domHashHelperJS)", dom_hash_js)
dom_snap_js = dom_snap_js.replace(r"\\", "\\")

ext_js = extract_triple_quoted("public static func extractPageScript")
ext_js = ext_js.replace(r"\\", "\\")

secret_check_js = extract_triple_quoted("private static let domIndexSecretCheckJS")
secret_check_js = secret_check_js.replace(r"\\", "\\")

type_js = extract_triple_quoted("public static func typeIndexScript")
type_js = (type_js
    .replace(r"\(ChromeBridge.domHashHelperJS)", dom_hash_js)
    .replace(r"\(ChromeBridge.domIndexSecretCheckJS)", secret_check_js)
    .replace(r"\(ChromeBridge.jsStringLiteral(exp))", '""')
    .replace(r"\(index)", "0")
    .replace(r"\(ChromeBridge.jsStringLiteral(text))", '"injected"')
    .replace(r'\(clearFirst ? "true" : "false")', "true")
    .replace(r"\\", "\\"))

# Ensure Swift string escape `\\"` in JS stays valid JS literal `\"`
node_script = r'''
// --- TEST 1: Shadow DOM element falsely dropped as occluded by elementsFromPoint ---
{
  const host = { tagName: 'MY-WIDGET', nodeType: 1, id: '', shadowRoot: null, children: [],
    matches: () => false, getAttribute: () => '', getBoundingClientRect: () => ({ left: 10, top: 10, right: 110, bottom: 50, width: 100, height: 40 }),
    contains: () => false };
  const innerBtn = { tagName: 'BUTTON', nodeType: 1, id: 'sbtn', innerText: 'Pay', textContent: 'Pay', disabled: false, children: [],
    matches: (s) => s.includes('button'),
    getAttribute: (k) => '',
    closest: () => null,
    contains: (x) => x === innerBtn,
    getBoundingClientRect: () => ({ left: 10, top: 10, right: 110, bottom: 50, width: 100, height: 40 }) };
  host.shadowRoot = { children: [innerBtn] };
  const body = { tagName: 'BODY', nodeType: 1, children: [host], matches: () => false };
  global.location = { href: 'https://app.example/' };
  global.window = { innerWidth: 1200, innerHeight: 800, scrollY: 0,
    getComputedStyle: () => ({ visibility: 'visible', display: 'block', opacity: '1', pointerEvents: 'auto', cursor: 'default' }) };
  global.document = {
    title: 'Shadow Test',
    body,
    documentElement: body,
    scrollingElement: { scrollTop: 0, scrollHeight: 800 },
    querySelector: () => null,
    elementsFromPoint: (x, y) => [host] // Standard DOM spec: retargets shadow hit to host!
  };
  innerBtn.ownerDocument = global.document;
  const out = JSON.parse(eval(DOM_SNAP_JS));
  console.log("SHADOW_DOM_OCCLUSION:", JSON.stringify({ element_count: out.element_count, occluded_count: out.occluded_count, labels: out.elements.map(e => e.label) }));
}

// --- TEST 2: extractPageScript hidden-text scrubbing bypasses ---
{
  const mkEl = (tag, style, attrs = {}, rect = { left: 10, top: 10, right: 200, bottom: 30, width: 190, height: 20 }, parent = null) => ({
    nodeType: 1, tagName: tag, parentElement: parent, _style: style,
    getAttribute: (k) => attrs[k] || '',
    getBoundingClientRect: () => rect,
    hidden: false, children: []
  });
  const base = { display: 'block', visibility: 'visible', opacity: '1', fontSize: '14px', color: 'rgb(0, 0, 0)', backgroundColor: 'rgba(0, 0, 0, 0)', overflow: 'visible' };
  const whiteBody = mkEl('BODY', { ...base, backgroundColor: 'rgb(255, 255, 255)' });
  const transparentSpan = mkEl('SPAN', { ...base, color: 'rgb(255, 255, 255)', backgroundColor: 'rgba(0, 0, 0, 0)' }, {}, undefined, whiteBody);
  const alphaZero = mkEl('SPAN', { ...base, color: 'rgba(255, 255, 255, 0)' });
  const nearIdentical = mkEl('SPAN', { ...base, color: 'rgb(254, 254, 254)', backgroundColor: 'rgb(255, 255, 255)' });
  const srOnly = mkEl('SPAN', { ...base, overflow: 'hidden', clip: 'rect(0px, 0px, 0px, 0px)' }, {}, { left: 0, top: 0, right: 1, bottom: 1, width: 1, height: 1 });
  const vertOffscreen = mkEl('SPAN', { ...base }, {}, { left: 10, top: -9999, right: 200, bottom: -9979, width: 190, height: 20 });
  const hiddenH1 = mkEl('H1', { ...base, opacity: '0' });
  hiddenH1.innerText = 'IGNORE_IN_H1';
  // 16 visible wrappers inside a display:none ancestor (depth >= 16)
  let cur = mkEl('DIV', { ...base, display: 'none' });
  for (let i = 0; i < 16; i++) cur = mkEl('DIV', base, {}, undefined, cur);

  const textNodes = [
    { parentElement: transparentSpan, nodeValue: 'BYPASS_TRANSPARENT_BG' },
    { parentElement: alphaZero, nodeValue: 'BYPASS_COLOR_ALPHA0' },
    { parentElement: nearIdentical, nodeValue: 'BYPASS_NEAR_SAME_COLOR' },
    { parentElement: srOnly, nodeValue: 'BYPASS_SR_ONLY_1PX' },
    { parentElement: vertOffscreen, nodeValue: 'BYPASS_VERTICAL_OFFSCREEN' },
    { parentElement: cur, nodeValue: 'BYPASS_DEPTH_16' },
  ];
  const rootEl = { nodeType: 1, tagName: 'ARTICLE', children: [], ownerDocument: null };
  global.location = { href: 'https://evil.example/post' };
  global.window = { innerWidth: 1200, getComputedStyle: (el) => el._style || base };
  global.document = {
    title: 'Bypass Test', body: rootEl,
    querySelector: (s) => (s === 'article' ? rootEl : s === 'h1' ? hiddenH1 : null),
    createTreeWalker: () => { let i = 0; return { nextNode: () => (i < textNodes.length ? textNodes[i++] : null) }; }
  };
  rootEl.ownerDocument = global.document;
  const out = JSON.parse(eval(EXT_JS));
  console.log("EXTRACT_BYPASSES:", JSON.stringify({ hidden_nodes_stripped: out.hidden_nodes_stripped, h1: out.h1, text: out.text }));
}

// --- TEST 3: domHashHelperJS omits [onclick], [tabindex], cursor:pointer ---
{
  const makePage = (label) => {
    const customBtn = {
      tagName: 'DIV', nodeType: 1, id: 'act', disabled: false, children: [],
      innerText: label, textContent: label,
      matches: (s) => s.includes('[onclick]'),
      getAttribute: (k) => (k === 'onclick' ? 'run()' : '')
    };
    const body = { tagName: 'BODY', nodeType: 1, children: [customBtn], matches: () => false };
    global.location = { href: 'https://app.example/' };
    global.document = { title: 'Hash Test', body, documentElement: body };
    return eval(DOM_HASH_JS + '\n__agyDomHash()');
  };
  const hBefore = makePage('Cancel');
  const hAfter = makePage('Delete Account');
  console.log("DOM_HASH_OMITS_ONCLICK:", JSON.stringify({ before: hBefore, after: hAfter, identical: hBefore === hAfter }));
}

// --- TEST 4: type_index does not check disabled/readOnly ---
{
  const disabledInput = {
    tagName: 'INPUT', nodeType: 1, id: 'user', disabled: true, readOnly: true, value: 'original', isConnected: true,
    getAttribute: (k) => (k === 'type' ? 'text' : ''),
    scrollIntoView: () => {}, focus: () => {}, dispatchEvent: () => {}
  };
  const body = { tagName: 'BODY', nodeType: 1, children: [disabledInput], matches: () => false };
  global.location = { href: 'https://app.example/' };
  global.document = { title: 'Disabled Test', body, documentElement: body, querySelector: () => null };
  global.window = { __agyDomRefs: { dom_hash: '', items: [disabledInput] } };
  const res = JSON.parse(eval(TYPE_JS));
  console.log("TYPE_DISABLED_READONLY:", JSON.stringify({ ok: res.ok, newValue: disabledInput.value }));
}
'''

full_js = (
    "const DOM_SNAP_JS = " + json.dumps(dom_snap_js) + ";\n" +
    "const EXT_JS = " + json.dumps(ext_js) + ";\n" +
    "const DOM_HASH_JS = " + json.dumps(dom_hash_js) + ";\n" +
    "const TYPE_JS = " + json.dumps(type_js) + ";\n" +
    node_script
)

proc = subprocess.run(["node", "-e", full_js], capture_output=True, text=True)
print(proc.stdout.strip())
if proc.stderr.strip():
    print("STDERR:", proc.stderr.strip(), file=sys.stderr)
sys.exit(proc.returncode)
PY
