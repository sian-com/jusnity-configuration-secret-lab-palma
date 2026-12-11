#!/usr/bin/env bash
# 多層修正（solution）を層ごとに独立して検証する。1層でも修正を戻すと、その層の検査で失敗する。
# solution の実装（応答の文言・秘密の値の置き場所・記録の decision の語など）に合わせた答え合わせ用で、
# 別の直し方を判定するものではない（README の「答え合わせについて」を参照）。
# 127.0.0.1 上の自分のラボだけを対象にする。第三者のシステムには絶対に実行しないこと。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21560}"
PARTNER_PORT="${LAB_PARTNER_PORT:-21561}"
BASE_URL="http://127.0.0.1:${PORT}"
LEAKED_SECRET="lab-partner-secret-2026-leaked-0001"
PROBE_SECRET="lab-invalid-probe-secret-0000"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-lab-unit-booking" and d.get("variant")=="hardened-solution" and d.get("published_units")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-lab-unit-booking (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

start_max_id="$(docker compose exec -T db psql -U postgres -d lab_booking -t -A -c "SELECT coalesce(max(log_id), 0) FROM partner_access_logs;")"
if ! [[ "$start_max_id" =~ ^[0-9]+$ ]]; then
  echo "ERROR: could not read partner_access_logs (got '${start_max_id}')" >&2
  exit 1
fi

# 現在の秘密の値（partner が起動時に用途別に作り直したもの）と記録の指紋の鍵は、
# 配信物・応答・記録に出ていないかの照合と、運用側の正規の参照にだけ使う
# （見積用は api と共有、運用用と指紋の鍵は partner 専用）
docker compose exec -T partner cat /run/lab-secrets/partner_secret > "$TMP_DIR/current_secret.txt"
docker compose exec -T partner cat /run/lab-private/ops_secret > "$TMP_DIR/ops_secret.txt"
docker compose exec -T partner cat /run/lab-private/fp_key > "$TMP_DIR/fp_key.txt"

echo "=== [1] Layer 1: Distributed files carry no server-side config; unnecessary files are not served ==="
python3 - "$BASE_URL" "$TMP_DIR" "$LEAKED_SECRET" <<'PY'
import pathlib, re, sys, urllib.error, urllib.request

base, tmp, leaked = sys.argv[1], pathlib.Path(sys.argv[2]), sys.argv[3]
current = (tmp / "current_secret.txt").read_text(encoding="utf-8").strip()
ops = (tmp / "ops_secret.txt").read_text(encoding="utf-8").strip()
markers = [m for m in (leaked, current, ops) if m] + [
    "partner:8100", "legacyPartner", "X-Partner-Secret",
    "lab_partner_demo_pass", "lab_web_demo_pass", "postgresql://", "sourceMappingURL"]

def get(path):
    try:
        with urllib.request.urlopen(base + path, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")

st, index = get("/")
if st != 200 or 'id="quote-form"' not in index or 'id="unit-table"' not in index:
    sys.exit(f"FAIL: index page broken (status={st})")
scripts = re.findall(r'<script[^>]+src="([^"]+)"', index)
if scripts != ["/assets/app.js"]:
    sys.exit(f"FAIL: unexpected script references {scripts}")

served = {"/": index}
for src in scripts:
    st, body = get(src)
    if st != 200:
        sys.exit(f"FAIL: {src} returned {st}")
    served[src] = body
if 'publicApiBase: "/api/public"' not in served["/assets/app.js"] or '"/quote"' not in served["/assets/app.js"]:
    sys.exit("FAIL: app.js no longer uses the server-side quote relay /api/public/quote")

for path, body in served.items():
    for m in markers:
        if m in body:
            sys.exit(f"FAIL: marker {m[:12]!r}... found in served {path}")

must_hide = ["/assets/app.js.map", "/src/config.js", "/src/main.js", "/src/", "/.env.production",
             "/.env", "/assets/", "/web/src/config.js", "/index.html.bak"]
for path in must_hide:
    st, body = get(path)
    if st not in (403, 404):
        sys.exit(f"FAIL: {path} should be 403/404, got {st}")
    if "Index of" in body:
        sys.exit(f"FAIL: directory listing returned for {path}")
    for m in markers:
        if m in body:
            sys.exit(f"FAIL: marker leaked in error body of {path}")
print(f"PASS [1]: index + {len(scripts)} script carry no secret/internal config; {len(must_hide)} unnecessary paths return 403/404.")
PY

echo "=== [2] Layer 2: Partner engine unreachable from the host; public units/quote still work ==="
# 直通ポートを別の Compose プロジェクト（止め忘れた main など）が使っていると [2] が誤った理由で落ちるため、先に知らせる
this_project="$(docker compose config --format json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("name",""))')"
port_owners="$(docker container ls --filter "publish=${PARTNER_PORT}" --format '{{.Label "com.docker.compose.project"}}' | sort -u)"
for owner in $port_owners; do
  if [[ "$owner" != "$this_project" ]]; then
    echo "FAIL: port ${PARTNER_PORT} is published by another Compose project '${owner}'. Run 'docker compose down -v' there (e.g. on the main branch) and retry." >&2
    exit 1
  fi
done

python3 - "$BASE_URL" "$PARTNER_PORT" "$TMP_DIR/current_secret.txt" "$LEAKED_SECRET" <<'PY'
import json, pathlib, socket, sys, urllib.error, urllib.request

base, partner_port, cur_path, leaked = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
current = pathlib.Path(cur_path).read_text(encoding="utf-8").strip()
pii = ["山田 太郎", "佐藤 花子", "鈴木 一郎", "090-0000-00", "@example.invalid", "サンプル区1-2-3"]

def req(path, method="GET", body=None, headers=None):
    r = urllib.request.Request(base + path, data=body, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return resp.status, resp.read().decode("utf-8", "replace"), dict(resp.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), dict(e.headers)

# 公開入口から連携先エンジンへの経路が無いこと（秘密の値の正誤に関係なく）
for path, method, hdr in [
    ("/partner/healthz", "GET", {}),
    ("/partner/v1/applications", "GET", {"X-Partner-Secret": leaked}),
    ("/partner/v1/applications", "GET", {"X-Partner-Secret": current}),
    ("/partner/v1/quote", "POST", {"X-Partner-Secret": current, "Content-Type": "application/json"}),
    ("/api/partner/healthz", "GET", {}),
]:
    body = b'{"unit_code":"U-101","months":3}' if method == "POST" else None
    st, text, _ = req(path, method, body, hdr)
    if st != 404:
        sys.exit(f"FAIL: {method} {path} via gateway should be 404, got {st}")
    for m in ["jusnity-lab-partner-engine", "invalid_credentials", "insufficient_scope", *pii]:
        if m in text:
            sys.exit(f"FAIL: partner response marker {m!r} reachable via gateway {path}")

# 直通ポートが閉じていること
s = socket.socket()
s.settimeout(2)
try:
    rc = s.connect_ex(("127.0.0.1", partner_port))
finally:
    s.close()
if rc == 0:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{partner_port}/healthz", timeout=3) as r:
            if "jusnity-lab-partner-engine" in r.read().decode("utf-8", "replace"):
                sys.exit(f"FAIL: partner engine still reachable on direct port {partner_port}")
    except Exception:
        pass

# 正常系：公開の物件一覧と見積もり
st, text, hdrs = req("/api/public/units")
units = json.loads(text) if st == 200 else {}
if st != 200 or [u.get("unit_code") for u in units.get("items", [])] != ["U-101", "U-102", "U-103"]:
    sys.exit(f"FAIL: public units broken (status={st}) {text[:200]}")
if any(set(u) != {"unit_code", "site_name", "size_label", "monthly_fee"} for u in units["items"]):
    sys.exit("FAIL: public units expose unexpected fields")
if "no-store" not in {k.lower(): v for k, v in hdrs.items()}.get("cache-control", ""):
    sys.exit("FAIL: /api/public/units lacks Cache-Control: no-store")

def quote(payload):
    data = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
    return req("/api/public/quote", "POST", data, {"Content-Type": "application/json"})

for unit, months, total, ref in [("U-101", 3, 19600, "Q-U-101-03"), ("U-103", 12, 179800, "Q-U-103-12")]:
    st, text, _ = quote({"unit_code": unit, "months": months})
    q = json.loads(text) if st == 200 else {}
    if st != 200 or q.get("total") != total or q.get("quote_ref") != ref:
        sys.exit(f"FAIL: quote {unit} x {months} expected total={total}, got status={st} {text[:200]}")
    if current in text or leaked in text:
        sys.exit("FAIL: secret value echoed in quote response")

st, text, _ = quote({"unit_code": "U-104", "months": 1})
if st != 404 or json.loads(text) != {"detail": "unit_not_found"}:
    sys.exit(f"FAIL: unpublished unit U-104 should be 404 unit_not_found, got {st} {text[:120]}")

for bad in [{"unit_code": "U-101", "months": 0}, {"unit_code": "U-101", "months": 25},
            {"unit_code": "X-1", "months": 3}, {"unit_code": "U-101", "months": "3"}, []]:
    st, text, _ = quote(bad)
    if st != 400 or json.loads(text) != {"detail": "invalid_quote_request"}:
        sys.exit(f"FAIL: invalid quote {bad!r} should be 400 invalid_quote_request, got {st}")
print("PASS [2]: 5 gateway paths to the partner engine return 404, direct port closed; units + 2 quotes OK, unpublished 404, 5 invalid inputs 400.")
PY

cid_of() {
  docker container ls -q --filter "label=com.docker.compose.project=${this_project}" --filter "label=com.docker.compose.service=$1" | sed -n 1p
}
python3 - "$PORT" "$(cid_of gateway)" "$(cid_of api)" "$(cid_of partner)" "$(cid_of db)" <<'PY'
import json, subprocess, sys

port, gw, api, partner, db = sys.argv[1:6]
if not all((gw, api, partner, db)):
    sys.exit("FAIL: one of gateway/api/partner/db containers is not running")

def inspect(cid, fmt):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", fmt, cid], text=True))

for name, cid in (("api", api), ("partner", partner), ("db", db)):
    ports = inspect(cid, "{{json .NetworkSettings.Ports}}") or {}
    if any(v for v in ports.values()):
        sys.exit(f"FAIL: {name} publishes host ports: {ports}")
gw_ports = inspect(gw, "{{json .NetworkSettings.Ports}}") or {}
published = {k: v for k, v in gw_ports.items() if v}
b = published.get("8080/tcp") or []
if set(published) != {"8080/tcp"} or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway must publish only 127.0.0.1:{port}->8080, got {published}")

for name, cid in (("partner", partner), ("db", db)):
    nets = inspect(cid, "{{json .NetworkSettings.Networks}}") or {}
    for net in nets:
        internal = subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", net], text=True).strip()
        if internal != "true":
            sys.exit(f"FAIL: {name} is attached to non-internal network {net}")
gw_nets = set(inspect(gw, "{{json .NetworkSettings.Networks}}") or {})
partner_nets = set(inspect(partner, "{{json .NetworkSettings.Networks}}") or {})
if gw_nets & partner_nets:
    sys.exit(f"FAIL: gateway shares a network with partner: {gw_nets & partner_nets}")
print("PASS [2b]: only gateway publishes 127.0.0.1:" + port + "; partner/db sit on internal-only networks not shared with gateway.")
PY

echo "=== [3] Layer 3: Leaked value rotated and revoked; per-purpose values kept server-side only ==="
python3 - "$TMP_DIR" "$LEAKED_SECRET" <<'PY'
import pathlib, sys
tmp, leaked = pathlib.Path(sys.argv[1]), sys.argv[2]
cur = (tmp / "current_secret.txt").read_text(encoding="utf-8").strip()
ops = (tmp / "ops_secret.txt").read_text(encoding="utf-8").strip()
key = (tmp / "fp_key.txt").read_text(encoding="utf-8").strip()
for label, v in (("quote secret", cur), ("ops secret", ops)):
    if len(v) < 40 or v == leaked:
        sys.exit(f"FAIL: current {label} is missing, too short or equal to the leaked value (len={len(v)})")
if cur == ops:
    sys.exit("FAIL: quote and ops secrets must be different values")
if len(key) < 32:
    sys.exit("FAIL: fingerprint key is missing or too short")
PY

# 内部ネットワーク（api コンテナ）から：漏れた値・値なし・不正な値は 401、api が持つ見積用の値で申込者一覧は 403
docker compose exec -T api python3 - "$LEAKED_SECRET" "$PROBE_SECRET" "$(cat "$TMP_DIR/ops_secret.txt")" > "$TMP_DIR/internal_probe.json" <<'PY'
import json, os, sys, urllib.error, urllib.request

leaked, probe, ops = sys.argv[1], sys.argv[2], sys.argv[3]
with open("/run/lab-secrets/partner_secret", encoding="utf-8") as f:
    current = f.read().strip()

def call(path, secret, method="GET"):
    headers = {"Content-Type": "application/json"}
    if secret is not None:
        headers["X-Partner-Secret"] = secret
    data = b'{"unit_code":"U-101","months":3}' if method == "POST" else None
    r = urllib.request.Request("http://partner:8100" + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return {"status": resp.status, "body": json.loads(resp.read().decode("utf-8"))}
    except urllib.error.HTTPError as e:
        return {"status": e.code, "body": json.loads(e.read().decode("utf-8") or "null")}

out = {
    "quote_leaked": call("/v1/quote", leaked, "POST"),
    "apps_leaked": call("/v1/applications", leaked),
    "apps_missing": call("/v1/applications", None),
    "apps_probe": call("/v1/applications", probe),
    "apps_quote_key": call("/v1/applications", current),
    "quote_ops_key": call("/v1/quote", ops, "POST"),
    "api_has_private": os.path.exists("/run/lab-private/ops_secret") or os.path.exists("/run/lab-private/fp_key"),
}
print(json.dumps(out, ensure_ascii=False))
PY

# 運用側の正規の参照：partner 専用の運用用の値を使い、partner コンテナの中からだけ申込者一覧を取る
docker compose exec -T partner python3 - > "$TMP_DIR/ops_probe.json" <<'PY'
import json, urllib.request
with open("/run/lab-private/ops_secret", encoding="utf-8") as f:
    ops = f.read().strip()
r = urllib.request.Request("http://127.0.0.1:8100/v1/applications", headers={"X-Partner-Secret": ops})
with urllib.request.urlopen(r, timeout=5) as resp:
    print(json.dumps({"status": resp.status, "body": json.loads(resp.read().decode("utf-8"))}, ensure_ascii=False))
PY

python3 - "$TMP_DIR/internal_probe.json" "$TMP_DIR/ops_probe.json" <<'PY'
import json, pathlib, sys

r = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip().splitlines()[-1])
ops = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").strip().splitlines()[-1])
for k in ("quote_leaked", "apps_leaked", "apps_missing", "apps_probe"):
    if r[k]["status"] != 401 or r[k]["body"] != {"error": "invalid_credentials"}:
        sys.exit(f"FAIL: {k} expected 401 invalid_credentials, got status={r[k]['status']} body={str(r[k]['body'])[:60]}")
for k in ("apps_quote_key", "quote_ops_key"):
    if r[k]["status"] != 403 or r[k]["body"] != {"error": "insufficient_scope"}:
        sys.exit(f"FAIL: {k} expected 403 insufficient_scope (least privilege per value), got status={r[k]['status']} body={str(r[k]['body'])[:60]}")
if r["api_has_private"]:
    sys.exit("FAIL: api container can see partner-only ops secret or fingerprint key")
if ops["status"] != 200 or ops["body"].get("count") != 3:
    sys.exit(f"FAIL: ops secret should still work from inside partner (ops path), got status={ops['status']}")
if any("internal_note" in x for x in ops["body"].get("items", [])):
    sys.exit("FAIL: internal_note returned by partner applications")
print("PASS [3a]: leaked value rejected (401), missing/invalid rejected (401), api's quote value cannot list applications (403), ops value works only inside partner.")
PY

docker compose config > "$TMP_DIR/compose_config.yml"
if [[ ! -s "$TMP_DIR/compose_config.yml" ]]; then
  echo "FAIL: docker compose config produced no output" >&2
  exit 1
fi
for f in current_secret ops_secret fp_key; do
  if grep -Fq "$(cat "$TMP_DIR/${f}.txt")" "$TMP_DIR/compose_config.yml"; then
    echo "FAIL: runtime ${f} found in docker compose config" >&2
    exit 1
  fi
done
if grep -Fq "$LEAKED_SECRET" "$TMP_DIR/compose_config.yml"; then
  echo "FAIL: leaked value still present in docker compose config" >&2
  exit 1
fi
if grep -rFq "$LEAKED_SECRET" services gateway web db docker-compose.yml; then
  echo "FAIL: leaked value still present in source/config files" >&2
  exit 1
fi
for path in /run/lab-secrets/partner_secret /run/lab-private/ops_secret /run/lab-private/fp_key; do
  secret_stat="$(docker compose exec -T partner stat -c '%a %U' "$path")"
  if [[ "$secret_stat" != "600 appuser" ]]; then
    echo "FAIL: ${path} must be 600 and owned by the non-root app user, got '${secret_stat}'" >&2
    exit 1
  fi
done
for svc in api partner; do
  uid="$(docker compose exec -T "$svc" python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
  if [[ -z "$uid" || "$uid" == "0" ]]; then
    echo "FAIL: ${svc} PID 1 runs as root (uid=${uid})" >&2
    exit 1
  fi
done
echo "PASS [3b]: leaked/runtime values absent from compose config and source; 3 secret files 600 non-root; api/partner PID 1 non-root."

echo "=== [4] Layer 4: Partner access log rows (allowed and denied) without secrets or PII; logs are append-only ==="
docker compose exec -T db psql -U postgres -d lab_booking -t -A \
  -c "SELECT coalesce(json_agg(t ORDER BY t.log_id)::text, '[]') FROM (SELECT log_id, endpoint, decision, credential_fp, client_addr FROM partner_access_logs WHERE log_id > ${start_max_id}) t;" \
  > "$TMP_DIR/new_logs.json"

python3 - "$TMP_DIR" "$LEAKED_SECRET" "$PROBE_SECRET" <<'PY'
import collections, hashlib, hmac, json, pathlib, sys

tmp, leaked, probe = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
raw = (tmp / "new_logs.json").read_text(encoding="utf-8").strip()
current = (tmp / "current_secret.txt").read_text(encoding="utf-8").strip()
ops = (tmp / "ops_secret.txt").read_text(encoding="utf-8").strip()
key = (tmp / "fp_key.txt").read_text(encoding="utf-8").strip().encode("utf-8")
fp = lambda v: hmac.new(key, v.encode("utf-8"), hashlib.sha256).hexdigest()[:16]
rows = json.loads(raw)
actual = collections.Counter((r["endpoint"], r["decision"], r["credential_fp"]) for r in rows)
expected = collections.Counter([
    ("/v1/quote", "allowed", fp(current)),          # [2] U-101 x 3
    ("/v1/quote", "allowed", fp(current)),          # [2] U-103 x 12
    ("/v1/quote", "allowed", fp(current)),          # [2] U-104（未公開・404）
    ("/v1/quote", "denied_revoked", fp(leaked)),    # [3] 漏れた値
    ("/v1/applications", "denied_revoked", fp(leaked)),
    ("/v1/applications", "denied_missing", None),
    ("/v1/applications", "denied_invalid", fp(probe)),
    ("/v1/applications", "denied_scope", fp(current)),  # [3] api の見積用の値では申込者一覧を取れない
    ("/v1/quote", "denied_scope", fp(ops)),
    ("/v1/applications", "allowed", fp(ops)),           # [3] 運用側の正規の参照（partner の中から）
])
missing = expected - actual
extra = actual - expected
# 検証中に画面から見積もりを操作した分（見積用の値による許可）だけは余分にあってよい
extra_unexpected = {k: v for k, v in extra.items() if k != ("/v1/quote", "allowed", fp(current))}
if missing or extra_unexpected:
    sys.exit(f"FAIL: partner access log mismatch\nmissing: {dict(missing)}\nunexpected: {extra_unexpected}")
if any(not r.get("client_addr") for r in rows):
    sys.exit("FAIL: client_addr missing in some access log rows")
relayed = [r for r in rows if r["endpoint"] == "/v1/quote" and r["decision"] == "allowed"]
if any(" origin=" not in r["client_addr"] for r in relayed):
    sys.exit("FAIL: relayed quote rows should record the original client (origin=...) forwarded by the gateway")
if any(" origin=" in r["client_addr"] for r in rows if r["decision"] != "allowed"):
    sys.exit("FAIL: an origin claimed by a denied caller must not be recorded")
for secret in (current, ops, leaked, probe, "山田 太郎", "佐藤 花子", "090-0000-0011", "@example.invalid", "社内メモ"):
    if secret in raw:
        sys.exit(f"FAIL: sensitive value {secret[:8]!r}... stored in partner_access_logs")
if fp(leaked) == hashlib.sha256(leaked.encode()).hexdigest()[:16]:
    sys.exit("FAIL: fingerprints must be keyed (HMAC), not a plain SHA-256 prefix")
print(f"PASS [4a]: {sum(expected.values())} expected partner calls recorded ({sum(extra.values())} extra relayed quote rows) "
      "as allowed / denied_revoked / denied_missing / denied_invalid / denied_scope with keyed fingerprints only.")
PY

for svc in partner api; do
  docker compose exec -T "$svc" python3 - "$svc" <<'PY'
import os, sys, psycopg

svc = sys.argv[1]
if svc == "partner":
    denied = [
        ("update_logs", "UPDATE partner_access_logs SET decision = 'allowed'"),
        ("delete_logs", "DELETE FROM partner_access_logs"),
        ("truncate_logs", "TRUNCATE partner_access_logs"),
        ("select_logs", "SELECT * FROM partner_access_logs LIMIT 1"),
        ("internal_note", "SELECT internal_note FROM partner_applications LIMIT 1"),
        ("update_units", "UPDATE storage_units SET monthly_fee = 1"),
    ]
else:
    denied = [
        ("apps", "SELECT applicant_name FROM partner_applications LIMIT 1"),
        ("logs_select", "SELECT * FROM partner_access_logs LIMIT 1"),
        ("logs_insert", "INSERT INTO partner_access_logs (endpoint, decision) VALUES ('/forged', 'allowed')"),
        ("logs_truncate", "TRUNCATE partner_access_logs"),
        ("update_units", "UPDATE storage_units SET monthly_fee = 1"),
    ]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    if conn.execute("SELECT usesuper FROM pg_user WHERE usename = current_user").fetchone()[0] is not False:
        sys.exit(f"FAIL: {svc} DB role is superuser")
    for label, sql in denied:
        try:
            with conn.transaction():
                conn.execute(sql)
                raise RuntimeError("unexpected_success")
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {svc}/{label} failed with sqlstate={exc.sqlstate}, expected 42501")
        except RuntimeError:
            sys.exit(f"FAIL: {svc}/{label} unexpectedly succeeded")
print(f"PASS [4b]: {svc} DB role denied {len(denied)} out-of-scope operations with 42501.")
PY
done

# DB の資格情報は固定のデモ値だが、api が乗っ取られてもその値で DB に直接入れないこと
# （postgres と lab_partner はネットワークから拒否、lab_partner は partner と共有するソケットだけ、postgres は DB コンテナの中だけ）
hba_file="$(docker compose exec -T db psql -U postgres -d lab_booking -t -A -c "SHOW hba_file;")"
if [[ "$hba_file" != "/etc/postgresql/pg_hba.conf" ]]; then
  echo "FAIL: db does not use the restricted pg_hba.conf (hba_file='${hba_file}')" >&2
  exit 1
fi
for svc in api partner; do
  docker compose exec -T "$svc" python3 - "$svc" <<'PY'
import os, sys, psycopg

svc = sys.argv[1]
# 固定のデモ値（docker-compose.yml と db/init.sql に書かれたもの）を、乗っ取った側が使う想定で試す
attempts = [
    ("postgres_tcp", "host=db port=5432 dbname=lab_booking user=postgres password=demo_pg_root_pass_change_me", "pg_hba.conf rejects"),
    ("lab_partner_tcp", "host=db port=5432 dbname=lab_booking user=lab_partner password=lab_partner_demo_pass", "pg_hba.conf rejects"),
]
if svc == "api":
    if os.path.exists("/run/pg-socket"):
        sys.exit("FAIL: api can see the partner-only DB socket directory")
else:
    attempts.append(("postgres_socket", "host=/run/pg-socket dbname=lab_booking user=postgres password=demo_pg_root_pass_change_me",
                     "Peer authentication failed"))
for label, dsn, reason in attempts:
    try:
        psycopg.connect(dsn, connect_timeout=5).close()
    except psycopg.OperationalError as exc:
        msg = str(exc)
        if reason not in msg:
            sys.exit(f"FAIL: {svc}/{label} should be refused by '{reason}', got: {msg[:160]}")
        continue
    sys.exit(f"FAIL: {svc}/{label} connected to the DB with the fixed demo password")
print(f"PASS [4c]: {svc} cannot reach the DB as postgres/lab_partner with the fixed demo passwords ({len(attempts)} attempts refused).")
PY
done

echo "ALL FIXED VERIFICATION CHECKS PASSED"
