#!/usr/bin/env bash
# main ブランチ（脆弱性のある構成）で、4つの層の不具合を1つずつ再現する。
# どれか1つでも再現できなければ終了コード 1 で止まる（solution ブランチに当てると止まる）。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18740}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-response-mixup-lab"

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready?probe=$(date +%s%N)" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")==sys.argv[1] and d.get("members_seeded")==10 else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port, or the lab is not running)" >&2
  exit 1
fi
if ! docker compose ps --status running --services 2>/dev/null | grep -qx api; then
  echo "ERROR: the api service of this compose project is not running (run: docker compose up -d --build)" >&2
  exit 1
fi

python3 - "$BASE_URL" <<'PY'
import json
import subprocess
import sys
import threading
import urllib.error
import urllib.request
import uuid

BASE = sys.argv[1]
NAMES = {
    1001: "山田 太郎", 1002: "佐藤 花子", 1003: "鈴木 一郎", 1004: "高橋 美咲", 1005: "田中 健太",
    1006: "伊藤 彩", 1007: "渡辺 翔", 1008: "中村 結衣", 1009: "小林 大輔", 1010: "加藤 真央",
}
LABELS = {n: "架空カード ****00" + (str(n - 1000) * 2 if n < 1010 else "10") for n in NAMES}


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
            return r.status, r.read().decode("utf-8", "replace"), r.headers.get_all("Set-Cookie") or []
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), e.headers.get_all("Set-Cookie") or []
    except Exception as e:  # 接続できない・時間切れは -1 として返し、呼び出し側で失敗にする
        return -1, f"{type(e).__name__}: {e}", []


def cookie_pairs(set_cookies):
    return [sc.split(";", 1)[0].strip() for sc in set_cookies if "=" in sc.split(";", 1)[0]]


def login(n):
    st, body, sc = call("/login", body={"login_link": f"demo-login-{n}"})
    pairs = cookie_pairs(sc)
    if st != 200 or not pairs:
        fail(f"login for M-{n} returned {st} {body[:120]}")
    return "; ".join(pairs)


def whoami(cookie):
    st, body, _ = call(f"/api/me?probe={uuid.uuid4().hex}", cookie)
    if st != 200:
        return None
    try:
        return json.loads(body).get("member_code")
    except ValueError:
        return None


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


users = list(range(1001, 1007))
cookies = {n: login(n) for n in users}

print("=== [1] Layer 1: concurrent /mypage requests render another member's personal data ===")
mixed = None
for attempt in range(1, 4):
    for n, st, body, _ in burst(cookies):
        if st != 200:
            fail(f"/mypage for M-{n} returned {st} {body[:120]}")
        others = [m for m in users if m != n and NAMES[m] in body]
        if NAMES[n] not in body and others:
            mixed = (n, others[0])
            break
    if mixed:
        break
if not mixed:
    fail("could not reproduce the response mix-up in 3 bursts of concurrent /mypage requests")
print(f"REPRODUCED Layer 1: the /mypage response for M-{mixed[0]} showed {NAMES[mixed[1]]} (M-{mixed[1]}) instead of {NAMES[mixed[0]]}.")

print("=== [2] Layer 2: the renewed login cookie of another member is handed to the browser ===")
swap = None
for attempt in range(1, 4):
    for n, st, body, set_cookies in burst(cookies):
        for pair in cookie_pairs(set_cookies):
            who = whoami(pair)
            if who and who != f"M-{n}":
                swap = (n, who, pair)
                break
        if swap:
            break
    if swap:
        break
if not swap:
    fail("could not reproduce the login-cookie mix-up in 3 bursts of concurrent /mypage requests")
victim_no = int(swap[1].split("-")[1])
print(f"REPRODUCED Layer 2: the browser of M-{swap[0]} received a cookie that logs in as {swap[1]}.")

st, body, _ = call("/api/purchase", swap[2], {"event_code": "EV-02"})
if st != 200:
    fail(f"purchase with the mixed-up cookie returned {st}")
order = json.loads(body)
if order.get("member_code") != swap[1] or order.get("payment_label") != LABELS[victim_no]:
    fail(f"purchase was not executed as {swap[1]}: {order}")
print(f"REPRODUCED Layer 2: the browser of M-{swap[0]} bought EV-02 as {swap[1]} with '{order['payment_label']}' (order_id={order['order_id']}).")

st, body, _ = call("/api/withdraw", swap[2], {})
if st != 200 or json.loads(body).get("member_code") != swap[1]:
    fail(f"withdraw with the mixed-up cookie returned {st} {body[:120]}")
if whoami(cookies[victim_no]) != swap[1]:
    fail("could not confirm the victim's own session after the withdrawal")
st, body, _ = call(f"/api/me?probe={uuid.uuid4().hex}", cookies[victim_no])
if json.loads(body).get("status") != "withdrawn":
    fail(f"{swap[1]} is not in the withdrawn state: {body[:120]}")
print(f"REPRODUCED Layer 2: the browser of M-{swap[0]} put {swap[1]} into the withdrawn state.")

print("=== [3] Layer 3: the gateway cache serves one member's page and Set-Cookie to another member ===")
c7, c8 = login(1007), login(1008)
shared = f"/mypage?view={uuid.uuid4().hex}"
st_a, body_a, sc_a = call(shared, c7)
st_b, body_b, sc_b = call(shared, c8)
if st_a != 200 or NAMES[1007] not in body_a:
    fail(f"M-1007 could not open its own /mypage ({st_a})")
if st_b != 200 or NAMES[1007] not in body_b or NAMES[1008] in body_b:
    fail("M-1008 did not receive M-1007's cached page")
if not any(p in c7.split("; ") for p in cookie_pairs(sc_b)):
    fail("M-1008 did not receive M-1007's login cookie from the cache")
print("REPRODUCED Layer 3: M-1008 received M-1007's cached /mypage (渡辺 翔) together with M-1007's Set-Cookie.")

print("=== [4] Layer 4: 'revoke all sessions' does not invalidate cookies that the running server has cached ===")
c9 = login(1009)
if whoami(c9) != "M-1009":
    fail("M-1009 could not use its own session before revocation")
p = subprocess.run(["docker", "compose", "exec", "-T", "api", "python", "-m", "ops", "revoke-all"], capture_output=True, text=True, timeout=60)
if p.returncode != 0 or not p.stdout.strip().startswith("revoked_sessions="):
    fail(f"ops revoke-all failed rc={p.returncode} out={p.stdout.strip()} err={p.stderr.strip()[-300:]}")
if whoami(c9) != "M-1009":
    fail("the old cookie was rejected after revoke-all (layer 4 is not vulnerable)")
print(f"REPRODUCED Layer 4: ops reported '{p.stdout.strip()}', but M-1009's old cookie still returns 200 on /api/me.")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
