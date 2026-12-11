#!/usr/bin/env bash
# solution ブランチ（多層修正済み）で、4つの層の修正を1つずつ独立に確かめる。
# 正常系（自分の画面・自分の決済・ログインし直し・公開ページのキャッシュ）が壊れていないことも確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。Python の assert は使わない（if と sys.exit(1) で判定する）。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18740}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-response-mixup-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready?probe=$(date +%s%N)" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("variant")=="hardened-solution" and d.get("members_seeded")==10 else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (another service on this port, or the lab is not running)" >&2
  exit 1
fi
for svc in db api gateway; do
  if ! docker compose ps --status running --services 2>/dev/null | grep -qx "$svc"; then
    echo "ERROR: service '${svc}' of this compose project is not running (run: docker compose up -d --build)" >&2
    exit 1
  fi
done

python3 - "$BASE_URL" "$PORT" <<'PY'
import hashlib
import json
import subprocess
import sys
import threading
import urllib.error
import urllib.request
import uuid

BASE, PORT = sys.argv[1], sys.argv[2]
NAMES = {
    1001: "山田 太郎", 1002: "佐藤 花子", 1003: "鈴木 一郎", 1004: "高橋 美咲", 1005: "田中 健太",
    1006: "伊藤 彩", 1007: "渡辺 翔", 1008: "中村 結衣", 1009: "小林 大輔", 1010: "加藤 真央",
}
SUFFIX = {n: (str(n - 1000) * 2 if n < 1010 else "10") for n in NAMES}
PHONES = {n: f"090-0000-00{SUFFIX[n]}" for n in NAMES}
EMAILS = {n: f"m{n}.demo@example.invalid" for n in NAMES}
LABELS = {n: f"架空カード ****00{SUFFIX[n]}" for n in NAMES}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def call(path, cookie=None, body=None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method="POST" if data is not None else "GET")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    if cookie:
        req.add_header("Cookie", cookie)
    try:
        with OPENER.open(req, timeout=30) as r:
            return r.status, r.read().decode("utf-8", "replace"), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), e.headers
    except Exception as e:  # 接続できない・時間切れは -1（呼び出し側で不合格にする）
        return -1, f"{type(e).__name__}: {e}", None


def set_cookies(headers):
    return (headers.get_all("Set-Cookie") or []) if headers is not None else []


def pair_of(sc):
    return sc.split(";", 1)[0].strip()


def login(n):
    st, body, h = call("/login", body={"login_link": f"demo-login-{n}"})
    scs = set_cookies(h)
    if st != 200 or len(scs) != 1 or not pair_of(scs[0]).startswith("lab_sid="):
        fail(f"login for M-{n} returned {st} {body[:120]} set-cookie={scs}")
    if json.loads(body).get("member_code") != f"M-{n}":
        fail(f"login for M-{n} returned another member: {body[:120]}")
    return pair_of(scs[0])


def me(cookie):
    st, body, _ = call(f"/api/me?probe={uuid.uuid4().hex}", cookie)
    try:
        return st, json.loads(body)
    except ValueError:
        return st, {}


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_portal", "-t", "-A", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail(f"psql failed rc={p.returncode}: {p.stderr.strip()[-300:]}")
    return p.stdout.strip()


def burst(cookies, per_user=4):
    jobs = [n for n in cookies for _ in range(per_user)]
    results = [None] * len(jobs)
    barrier = threading.Barrier(len(jobs))

    def worker(i, n):
        barrier.wait()
        results[i] = (n,) + call(f"/mypage?r={uuid.uuid4().hex}", cookies[n])

    threads = [threading.Thread(target=worker, args=(i, n)) for i, n in enumerate(jobs)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return results


def own_page_ok(n, body):
    if f"data-member-code='M-{n}'" not in body:
        return f"profile member code is not M-{n}"
    for marker in (NAMES[n], PHONES[n], EMAILS[n], LABELS[n]):
        if marker not in body:
            return f"own marker '{marker}' missing"
    for m in NAMES:
        if m == n:
            continue
        for marker in (NAMES[m], PHONES[m], EMAILS[m], LABELS[m], f"M-{m}"):
            if marker in body:
                return f"marker of M-{m} ('{marker}') found"
    return None


users = list(range(1001, 1007))
cookies = {n: login(n) for n in users}

print("=== [1] Layer 1: concurrent /mypage requests render only the requester's own data ===")
for n in users:
    st, body, _ = call(f"/mypage?r={uuid.uuid4().hex}", cookies[n])
    err = own_page_ok(n, body) if st == 200 else f"status {st}"
    if err:
        fail(f"sequential /mypage for M-{n}: {err}")
total = 0
for attempt in range(3):
    for n, st, body, _ in burst(cookies):
        total += 1
        if st != 200:
            fail(f"concurrent /mypage for M-{n} returned {st} {body[:120]}")
        err = own_page_ok(n, body)
        if err:
            fail(f"concurrent /mypage for M-{n}: {err}")
print(f"PASS [1]: {total} concurrent /mypage responses (3 bursts x 24) each contained only the requester's own name, phone, email and payment label.")

print("=== [2] Layer 2: every renewed Set-Cookie belongs to the requester; purchase/withdraw act as the requester ===")
checked = 0
for attempt in range(3):
    for n, st, body, h in burst(cookies):
        scs = set_cookies(h)
        if st != 200 or len(scs) != 1:
            fail(f"concurrent /mypage for M-{n} returned {st} with {len(scs)} Set-Cookie header(s)")
        sc = scs[0]
        if pair_of(sc) != cookies[n]:
            fail(f"M-{n} received a Set-Cookie that is not its own session")
        low = sc.lower()
        if "httponly" not in low or "samesite=lax" not in low or "path=/" not in low:
            fail(f"Set-Cookie for M-{n} lacks HttpOnly / SameSite=Lax / Path=/: {sc.split(';', 1)[1]}")
        checked += 1
for n in users:
    st, d = me(cookies[n])
    if st != 200 or d.get("member_code") != f"M-{n}":
        fail(f"M-{n}'s own cookie no longer resolves to M-{n}: {st} {d}")

before_orders = {n: int(psql(f"SELECT count(*) FROM lab_orders WHERE member_id = {n}")) for n in (1001, 1002)}
for n in (1001, 1002):
    st, body, _ = call("/api/purchase", cookies[n], {"event_code": "EV-03"})
    if st != 200:
        fail(f"purchase as M-{n} returned {st} {body[:120]}")
    d = json.loads(body)
    if d.get("member_code") != f"M-{n}" or d.get("payment_label") != LABELS[n]:
        fail(f"purchase as M-{n} was charged to another member: {d}")
after_orders = {n: int(psql(f"SELECT count(*) FROM lab_orders WHERE member_id = {n}")) for n in (1001, 1002)}
if any(after_orders[n] != before_orders[n] + 1 for n in (1001, 1002)):
    fail(f"order rows did not increase by exactly 1 per member: before={before_orders} after={after_orders}")
for label, cookie in (("no cookie", None), ("unknown cookie", f"lab_sid={uuid.uuid4().hex}")):
    st, body, _ = call("/api/purchase", cookie, {"event_code": "EV-01"})
    if st != 401 or json.loads(body) != {"detail": "login_required"}:
        fail(f"purchase with {label} expected 401 login_required, got {st} {body[:120]}")
# 同じ起動のまま再実行しても結果が変わらないよう、前回の [2] で退会にした M-1010 を active に戻してから確かめる
psql("UPDATE lab_members SET status = 'active' WHERE member_id = 1010")
c10 = login(1010)
st, body, _ = call("/api/withdraw", c10, {})
if st != 200 or json.loads(body) != {"member_code": "M-1010", "status": "withdrawn"}:
    fail(f"withdraw as M-1010 returned {st} {body[:120]}")
status_rows = psql("SELECT member_code || ':' || status FROM lab_members ORDER BY member_id").split()
if "M-1010:withdrawn" not in status_rows or any(r.endswith(":withdrawn") for r in status_rows if not r.startswith("M-1010:")):
    fail(f"withdraw changed members other than M-1010: {status_rows}")
st, d = me(c10)
if st != 401 or d != {"detail": "login_required"}:
    fail(f"the withdrawn member's cookie is still accepted on /api/me: {st} {d}")
st, body, _ = call("/login", body={"login_link": "demo-login-1010"})
if st != 401:
    fail(f"the withdrawn member can still log in: {st} {body[:120]}")
print(f"PASS [2]: {checked} concurrent Set-Cookie headers were each the requester's own session (HttpOnly, SameSite=Lax); purchases charged only the requester's own payment label; withdraw affected only M-1010, whose cookie and login link are rejected afterwards.")

print("=== [3] Layer 3: the gateway never serves one member's response to another; public page cache still works ===")
c7, c8 = login(1007), login(1008)
for first, second in ((1007, 1008), (1008, 1007)):
    ck = {1007: c7, 1008: c8}
    for path in ("/mypage", "/api/me"):
        shared = f"{path}?view={uuid.uuid4().hex}"
        st1, b1, h1 = call(shared, ck[first])
        st2, b2, h2 = call(shared, ck[second])
        if st1 != 200 or st2 != 200:
            fail(f"{path} shared-URL check returned {st1}/{st2}")
        if path == "/mypage":
            if own_page_ok(first, b1) or own_page_ok(second, b2):
                fail(f"{path}: the second member (M-{second}) did not get its own page (first=M-{first})")
        else:
            if json.loads(b1).get("member_code") != f"M-{first}" or json.loads(b2).get("member_code") != f"M-{second}":
                fail(f"{path}: identities mixed on a shared URL: {b1[:80]} / {b2[:80]}")
        if any(pair_of(sc) == ck[first] for sc in set_cookies(h2)):
            fail(f"{path}: M-{second} received M-{first}'s session cookie")
        for h in (h1, h2):
            cc = (h.get("Cache-Control") or "").lower()
            if "no-store" not in cc or "private" not in cc:
                fail(f"{path}: personal response lacks Cache-Control: no-store, private (got '{cc}')")
            if (h.get("X-Lab-Cache") or "") != "OFF":
                fail(f"{path}: personal response went through the gateway cache (X-Lab-Cache={h.get('X-Lab-Cache')})")
for path, cookie, body in (("/login", None, {"login_link": "demo-login-1001"}), ("/mypage", None, None), ("/api/me", None, None)):
    st, _, h = call(path, cookie, body)
    cc = (h.get("Cache-Control") or "").lower() if h is not None else ""
    if st not in (200, 401) or "no-store" not in cc:
        fail(f"{path} (status {st}) lacks Cache-Control: no-store (got '{cc}')")
ev = [call(f"/events", c7) for _ in range(2)]
if any(st != 200 or "EV-01" not in body for st, body, _ in ev):
    fail("/events (public page) is not served")
if ev[1][2].get("X-Lab-Cache") not in ("HIT", "UPDATING", "REVALIDATED"):
    fail(f"/events is no longer cached at the gateway (X-Lab-Cache={ev[1][2].get('X-Lab-Cache')})")
if any(set_cookies(h) for _, _, h in ev):
    fail("/events (cached public page) carries Set-Cookie")


def published(service):
    cid = subprocess.run(["docker", "compose", "ps", "-q", service], capture_output=True, text=True, timeout=60).stdout.strip()
    if not cid:
        fail(f"container for service '{service}' not found")
    out = subprocess.run(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        fail(f"docker inspect failed for {service}")
    return {k: v for k, v in (json.loads(out.stdout) or {}).items() if v}


if published("api") or published("db"):
    fail(f"api/db publish host ports: api={published('api')} db={published('db')}")
gw = published("gateway")
if list(gw) != ["8080/tcp"] or len(gw["8080/tcp"]) != 1 or gw["8080/tcp"][0].get("HostIp") != "127.0.0.1" or gw["8080/tcp"][0].get("HostPort") != PORT:
    fail(f"gateway is not published strictly on 127.0.0.1:{PORT}: {gw}")


def networks_internal(service):
    cid = subprocess.run(["docker", "compose", "ps", "-q", service], capture_output=True, text=True, timeout=60).stdout.strip()
    out = subprocess.run(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", cid], capture_output=True, text=True, timeout=60)
    if not cid or out.returncode != 0:
        fail(f"docker inspect failed for {service}")
    names = list((json.loads(out.stdout) or {}).keys())
    flags = {}
    for name in names:
        q = subprocess.run(["docker", "network", "inspect", "-f", "{{.Internal}}", name], capture_output=True, text=True, timeout=60)
        if q.returncode != 0:
            fail(f"docker network inspect failed for {name}")
        flags[name] = q.stdout.strip() == "true"
    return flags


for svc in ("api", "db"):
    flags = networks_internal(svc)
    if not flags or not all(flags.values()):
        fail(f"{svc} is attached to a network that is not internal-only: {flags}")
print("PASS [3]: shared-URL /mypage and /api/me never crossed members (both orders), personal responses are no-store/private and bypass the gateway cache, /events is still cached without Set-Cookie, only the gateway is published on 127.0.0.1, and api/db sit only on internal networks.")

print("=== [4] Layer 4: 'ops revoke-all' invalidates every existing cookie immediately; re-login works ===")
c9 = login(1009)
st, d = me(c9)
if st != 200 or d.get("member_code") != "M-1009":
    fail(f"M-1009's cookie did not work before revocation (positive control): {st} {d}")
# セッションの有効期限：発行から1時間を過ぎたセッションは、Cookie の期限を延ばしていても拒否される
c4_old = login(1004)
if me(c4_old)[0] != 200:
    fail("a fresh M-1004 session did not work (positive control for expiry)")
sha = hashlib.sha256(c4_old.split("=", 1)[1].encode("utf-8")).hexdigest()
psql(f"UPDATE lab_sessions SET issued_at = NOW() - interval '61 minutes' WHERE session_sha256 = '{sha}'")
st, d = me(c4_old)
if st != 401:
    fail(f"a session issued more than 1 hour ago is still accepted: {st} {d}")
st, d = me(cookies[1004])
if st != 200 or d.get("member_code") != "M-1004":
    fail(f"expiring one session affected another session of M-1004: {st} {d}")
print("PASS [4a]: a session issued more than 1 hour ago is rejected, while a newer session of the same member still works.")

p = subprocess.run(["docker", "compose", "exec", "-T", "api", "python", "-m", "ops", "revoke-all"], capture_output=True, text=True, timeout=60)
out = p.stdout.strip()
if p.returncode != 0 or not out.startswith("revoked_sessions=") or int(out.split("=", 1)[1]) < 1:
    fail(f"ops revoke-all failed rc={p.returncode} out='{out}' err={p.stderr.strip()[-300:]}")
active = psql("SELECT count(*) FROM lab_sessions WHERE revoked_at IS NULL")
if active != "0":
    fail(f"{active} session(s) remain active in lab_sessions after revoke-all")
orders_total_before = int(psql("SELECT count(*) FROM lab_orders"))
for n, ck in [(1009, c9)] + [(n, cookies[n]) for n in users]:
    st, d = me(ck)
    if st != 401 or d != {"detail": "login_required"}:
        fail(f"revoked cookie of M-{n} still accepted on /api/me: {st} {d}")
    st, body, _ = call(f"/mypage?r={uuid.uuid4().hex}", ck)
    if st != 401 or NAMES[n] in body:
        fail(f"revoked cookie of M-{n} still opens /mypage: {st}")
    st, body, _ = call("/api/purchase", ck, {"event_code": "EV-01"})
    if st != 401:
        fail(f"revoked cookie of M-{n} still purchases: {st} {body[:120]}")
if int(psql("SELECT count(*) FROM lab_orders")) != orders_total_before:
    fail("an order was created with a revoked cookie")
c9b = login(1009)
st, d = me(c9b)
if st != 200 or d.get("member_code") != "M-1009":
    fail(f"re-login after revoke-all does not work: {st} {d}")
st, body, _ = call("/api/purchase", c9b, {"event_code": "EV-01"})
if st != 200 or json.loads(body).get("payment_label") != LABELS[1009]:
    fail(f"purchase after re-login failed: {st} {body[:120]}")
print(f"PASS [4]: ops reported '{out}', 0 active sessions remain, each of the 7 revoked cookies was rejected with 401 on /api/me, /mypage and /api/purchase with no new orders, and re-login + purchase work.")
PY

echo "=== [5] Automated check for shared per-request state (scripts/check_shared_state.py) ==="
# 正の対照：教材の不具合と同じ形の小さな見本を、検査が確かに見つけること
cat > "$TMP_DIR/shared_state_fixture.py" <<'FIXTURE'
class Renderer:
    def __init__(self):
        self.member = None

    def load(self, member):
        self.member = member


RENDERER = Renderer()
_CACHE = {}


def handler(token, member):
    _CACHE[token] = member
    RENDERER.load(member)
FIXTURE
set +e
python3 scripts/check_shared_state.py "$TMP_DIR/shared_state_fixture.py" > "$TMP_DIR/fixture_out.txt" 2>&1
fixture_rc=$?
python3 scripts/check_shared_state.py app/main.py > "$TMP_DIR/app_out.txt" 2>&1
app_rc=$?
set -e
if [[ "$fixture_rc" -ne 1 ]] || ! grep -q " R1 " "$TMP_DIR/fixture_out.txt" || ! grep -q " R3 " "$TMP_DIR/fixture_out.txt"; then
  echo "FAIL: check_shared_state.py did not detect the known shared-state fixture (rc=${fixture_rc})" >&2
  cat "$TMP_DIR/fixture_out.txt" >&2
  exit 1
fi
if [[ "$app_rc" -ne 0 ]]; then
  echo "FAIL: shared per-request state found in app/main.py (rc=${app_rc})" >&2
  cat "$TMP_DIR/app_out.txt" >&2
  exit 1
fi
echo "PASS [5]: the checker detects the known fixture (R1, R3) and finds no shared per-request state in app/main.py."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
