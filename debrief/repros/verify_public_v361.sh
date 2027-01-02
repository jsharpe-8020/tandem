#!/usr/bin/env bash
# Logged-out public verification for Tandem v3.6.1, johnsharpe.8020lab.com, GitHub, LinkedIn Article 2, Freelancer, and PeoplePerHour.
# Usage: bash verify_public_v361.sh [--expect-fail-test]
set -euo pipefail

MODE="${1:-normal}"
FAIL=0
BAD_URL=""
if [[ "$MODE" == "--expect-fail-test" ]]; then
  BAD_URL="https://johnsharpe.8020lab.com/__planted_nonexistent_404_check__"
fi

check_url() {
  local label="$1" url="$2" mode="${3:-strict}"
  local tmp="/tmp/vp_v361_$$.body"
  local code
  code="$(curl -sSL -A "Mozilla/5.0" -o "$tmp" -w "%{http_code}" "$url" || echo "000")"
  echo "HTTP $code  $label ($url)"
  if [[ "$mode" == "strict" && "$code" != "200" ]]; then
    echo "FAIL: $label returned HTTP $code" >&2
    FAIL=1
  fi
  rm -f "$tmp"
}

if [[ -n "$BAD_URL" ]]; then
  check_url "planted-404" "$BAD_URL" strict
  exit $FAIL
fi

# 1. GitHub release v3.6.1 (logged-out REST API — HTML lazy-loads assets via include-fragment)
REL_TMP="/tmp/vp_v361_rel_$$.json"
REL_CODE="$(curl -sSL -A "Mozilla/5.0" -H "Accept: application/vnd.github+json" -o "$REL_TMP" -w "%{http_code}" "https://api.github.com/repos/jsharpe-8020/tandem/releases/tags/v3.6.1")"
echo "HTTP $REL_CODE  github-release-v3.6.1 (REST API)"
python3 - "$REL_TMP" "$REL_CODE" <<'PY' || FAIL=1
import json, re, sys
raw = open(sys.argv[1], encoding="utf-8", errors="replace").read()
code = sys.argv[2]
assert code == "200", f"HTTP {code}"
data = json.loads(raw)
assert data.get("tag_name") == "v3.6.1", data.get("tag_name")
names = [a.get("name") for a in data.get("assets", [])]
assert "Tandem.dmg" in names, f"missing Tandem.dmg in {names}"
body = data.get("body", "")
assert not re.search(r"\bMIT\b", body), "found MIT in release body"
assert not re.search(r"\bspine\b", body, re.I), "found spine in release body"
dmg = next(a for a in data["assets"] if a.get("name") == "Tandem.dmg")
print(f"PASS github-release-v3.6.1 tag={data['tag_name']} asset=Tandem.dmg size={dmg.get('size')} digest={dmg.get('digest')}")
PY
rm -f "$REL_TMP"

# 2. GitHub bio & pin (API)
GH_BIO="$(gh api user --jq '.bio' 2>/dev/null || echo "")"
echo "GH_BIO=$GH_BIO"
[[ "$GH_BIO" == *"Tandem Steplight"* ]] || { echo "FAIL: GH bio missing Tandem Steplight" >&2; FAIL=1; }
GH_PINS="$(gh api graphql -f query='{ user(login: "jsharpe-8020") { pinnedItems(first: 6, types: REPOSITORY) { nodes { ... on Repository { name } } } } }' --jq '[.data.user.pinnedItems.nodes[].name] | join(",")' 2>/dev/null || echo "")"
echo "GH_PINS=$GH_PINS"
[[ "$GH_PINS" == *"tandem"* ]] || { echo "FAIL: tandem not pinned" >&2; FAIL=1; }

# 3. Portfolio site + PDF SHA-256 parity
TS="$(date +%s)"
python3 - "$TS" <<'PY' || FAIL=1
import hashlib, pathlib, re, sys, urllib.request
ts = sys.argv[1]
def get(u):
    req = urllib.request.Request(u, headers={"User-Agent": "Mozilla/5.0", "Cache-Control": "no-cache"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return r.status, r.read()
for path, need_v, need_905 in [
    ("/", True, True),
    ("/resume.html", True, True),
    (f"/benchmarks.json?cb={ts}", True, True),
    (f"/llms.txt?cb={ts}", False, True),
]:
    st, raw = get("https://johnsharpe.8020lab.com" + path)
    txt = raw.decode("utf-8", "replace")
    assert st == 200, f"{path} HTTP {st}"
    if need_v: assert "v3.6.1" in txt, f"{path} missing v3.6.1"
    if need_905: assert "905/905" in txt, f"{path} missing 905/905"
    assert not re.search(r"\bMIT\b", txt), f"{path} has MIT"
    assert not re.search(r"\bspine\b", txt, re.I), f"{path} has spine"
    print(f"PASS site {path} HTTP={st} len={len(raw)}")
st, pdf_live = get(f"https://johnsharpe.8020lab.com/assets/John-Sharpe-Summary.pdf?cb={ts}")
pdf_local = pathlib.Path("/Users/johnsharpe/work/johnsharpe-site-upgrade/assets/John-Sharpe-Summary.pdf").read_bytes()
assert st == 200 and pdf_live == pdf_local, f"PDF mismatch HTTP={st}"
print(f"PASS site PDF sha={hashlib.sha256(pdf_live).hexdigest()[:16]}")
PY

# 4. LinkedIn Article 2 logged-out spine scrub
LI_TMP="/tmp/vp_v361_li_$$.html"
LI_CODE="$(curl -sSL -A "Mozilla/5.0" -o "$LI_TMP" -w "%{http_code}" "https://www.linkedin.com/pulse/build-automations-you-can-explain-your-laptop-closed-john-sharpe-fyy9c/")"
echo "HTTP $LI_CODE  linkedin-article-2"
python3 - "$LI_TMP" "$LI_CODE" <<'PY' || FAIL=1
import re, sys
body = open(sys.argv[1], encoding="utf-8", errors="replace").read()
code = sys.argv[2]
assert code == "200", f"HTTP {code}"
# Strip script/style/json noise and inspect visible article markup
clean = re.sub(r"<(script|style)[^>]*>.*?</\1>", " ", body, flags=re.S|re.I)
assert "4-part memory model" in clean, "missing 4-part memory model"
assert "Core happy path" in clean, "missing Core happy path"
assert not re.search(r"memory spine|Happy-path spine", clean, re.I), "residual spine phrasing found"
print("PASS linkedin-article-2 scrubbed")
PY
rm -f "$LI_TMP"

# 5. Freelancer & PeoplePerHour (record exact HTTP status; bot-walls may return 403/999)
check_url "freelancer-profile" "https://www.freelancer.com/u/jsharpe8020" record
check_url "peopleperhour-profile" "https://www.peopleperhour.com/freelancer/john-sharpe-data-extraction-web-scraping-sql-zvanyxmj" record

exit $FAIL
