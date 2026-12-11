"""教材用の小さなイベント予約サイト（架空データ）。

画面を開くたびにサーバー側で表示内容を組み立てて送る作り。
main ブランチには、同時に処理されるリクエストの間で利用者ごとの情報とログイン状態を
取り違える不具合を、教材として意図的に入れてある（実在のシステムの再現ではない）。
"""
import hashlib
import html
import os
import secrets
import time
from typing import Optional

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-response-mixup-lab"
VARIANT = "vulnerable-main"
COOKIE_NAME = "lab_sid"
SESSION_MAX_AGE = 3600
RECOMMEND_DELAY_SEC = 0.15  # おすすめイベントの計算を待つ時間を模した遅延（教材用）

app = FastAPI(title="Demo Event Portal (lab)", docs_url=None, redoc_url=None, openapi_url=None)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


class LoginIn(BaseModel):
    login_link: str


class PurchaseIn(BaseModel):
    event_code: str


# ---------------------------------------------------------------------------
# 教材用の不具合4（運用層）：ログイン状態の確認を速くするため、確認済みの Cookie を
# プロセス内の辞書に保持し、二度目からは DB を見ない。運用コマンド（ops.py）で DB 側の
# セッションを失効させても、動いているサーバーの中の辞書は消えず、古い Cookie が通り続ける。
# ---------------------------------------------------------------------------
_SESSION_CACHE: dict[str, int] = {}

MEMBER_COLUMNS = "member_id, member_code, full_name, phone, email, age, home_area, payment_label, status"


def authenticate(token: Optional[str]) -> Optional[dict]:
    if not token:
        return None
    digest = sha256_hex(token)
    with get_conn() as conn:
        member_id = _SESSION_CACHE.get(digest)
        if member_id is None:
            row = conn.execute(
                "SELECT member_id FROM lab_sessions WHERE session_sha256 = %s AND revoked_at IS NULL",
                (digest,),
            ).fetchone()
            if not row:
                return None
            member_id = row["member_id"]
            _SESSION_CACHE[digest] = member_id
        return conn.execute(f"SELECT {MEMBER_COLUMNS} FROM lab_members WHERE member_id = %s", (member_id,)).fetchone()


def load_recommended_events() -> list[dict]:
    with get_conn() as conn:
        rows = conn.execute("SELECT event_code, title, venue, starts_on FROM lab_events ORDER BY event_code").fetchall()
    time.sleep(RECOMMEND_DELAY_SEC)
    return rows


# ---------------------------------------------------------------------------
# 教材用の不具合1（応答データ層）：マイページを組み立てる部品をモジュールに1つだけ作り、
# 全利用者のリクエストで使い回す。読み込んだ会員情報を部品の中（self.member など）に置くため、
# 同時に処理される別のリクエストが上書きすると、他の利用者の氏名等で画面が組み立てられる。
# ---------------------------------------------------------------------------
class MyPageRenderer:
    def __init__(self):
        self.member: Optional[dict] = None
        self.orders: list[dict] = []
        self.messages: list[dict] = []
        self.recommended: list[dict] = []

    def load(self, member: dict) -> None:
        self.member = member
        with get_conn() as conn:
            self.orders = conn.execute(
                "SELECT o.order_id, o.event_code, e.title, o.payment_label FROM lab_orders o "
                "JOIN lab_events e ON e.event_code = o.event_code WHERE o.member_id = %s ORDER BY o.order_id DESC LIMIT 5",
                (member["member_id"],),
            ).fetchall()
            self.messages = conn.execute(
                "SELECT organizer_name, body_text FROM lab_messages WHERE member_id = %s ORDER BY message_id DESC LIMIT 3",
                (member["member_id"],),
            ).fetchall()
        self.recommended = load_recommended_events()

    def render(self) -> str:
        m = self.member or {}
        e = html.escape
        orders = "".join(f"<li>{e(o['event_code'])} {e(o['title'])}（{e(o['payment_label'])}）</li>" for o in self.orders)
        msgs = "".join(f"<li>{e(x['organizer_name'])}：{e(x['body_text'])}</li>" for x in self.messages)
        recs = "".join(f"<li>{e(r['event_code'])} {e(r['title'])}／{e(r['venue'])}</li>" for r in self.recommended)
        return (
            "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>マイページ（デモ）</title></head><body>"
            "<h1>マイページ</h1>"
            f"<dl id='profile' data-member-code='{e(str(m.get('member_code', '')))}'>"
            f"<dt>会員番号</dt><dd>{e(str(m.get('member_code', '')))}</dd>"
            f"<dt>氏名</dt><dd>{e(str(m.get('full_name', '')))}</dd>"
            f"<dt>電話番号</dt><dd>{e(str(m.get('phone', '')))}</dd>"
            f"<dt>メールアドレス</dt><dd>{e(str(m.get('email', '')))}</dd>"
            f"<dt>年齢</dt><dd>{e(str(m.get('age', '')))}</dd>"
            f"<dt>地域</dt><dd>{e(str(m.get('home_area', '')))}</dd>"
            f"<dt>登録済みの決済手段</dt><dd>{e(str(m.get('payment_label', '')))}</dd>"
            f"<dt>状態</dt><dd>{e(str(m.get('status', '')))}</dd></dl>"
            f"<h2>購入履歴</h2><ul>{orders}</ul>"
            f"<h2>主催者とのメッセージ</h2><ul>{msgs}</ul>"
            f"<h2>おすすめのイベント</h2><ul>{recs}</ul>"
            "</body></html>"
        )


PAGE_RENDERER = MyPageRenderer()


# ---------------------------------------------------------------------------
# 教材用の不具合2（セッション層）：ログイン状態の延長（Cookie の再発行）に使う値を
# モジュールに1つだけ作った部品（self.token）に置く。同時に処理される別のリクエストが
# 上書きすると、応答の Set-Cookie に他の利用者のログイン状態を証明する文字列が入り、
# そのブラウザは別の利用者としてログインした状態になる。
# ---------------------------------------------------------------------------
class SessionRenewer:
    def __init__(self):
        self.token: Optional[str] = None

    def begin(self, token: str) -> None:
        self.token = token

    def apply(self, response) -> None:
        response.set_cookie(COOKIE_NAME, self.token or "", max_age=SESSION_MAX_AGE, httponly=True, samesite="lax", path="/")


SESSION_RENEWER = SessionRenewer()


def login_required_json() -> JSONResponse:
    return JSONResponse({"detail": "login_required"}, status_code=401)


@app.get("/ready")
def ready():
    with get_conn() as conn:
        cnt = conn.execute("SELECT count(*) AS cnt FROM lab_members").fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "members_seeded": cnt}


@app.get("/", response_class=HTMLResponse)
def index():
    return (
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>イベント予約（デモ）</title></head><body>"
        "<h1>イベント予約（教材用のデモ・架空データ）</h1>"
        "<p><a href='/events'>イベント一覧</a> ／ <a href='/mypage'>マイページ</a></p>"
        "<p>ログインは POST /login に JSON（{\"login_link\": \"demo-login-1001\"}）を送ります（README 参照）。</p>"
        "</body></html>"
    )


@app.get("/events", response_class=HTMLResponse)
def events_page():
    with get_conn() as conn:
        rows = conn.execute("SELECT event_code, title, venue, starts_on, price_yen FROM lab_events ORDER BY event_code").fetchall()
    e = html.escape
    items = "".join(
        f"<li>{e(r['event_code'])} {e(r['title'])}／{e(r['venue'])}／{r['starts_on'].isoformat()}／{r['price_yen']}円</li>" for r in rows
    )
    return f"<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>イベント一覧（デモ）</title></head><body><h1>イベント一覧</h1><ul>{items}</ul></body></html>"


@app.post("/login")
def login(body: LoginIn):
    with get_conn() as conn:
        member = conn.execute(
            "SELECT member_id, member_code FROM lab_members WHERE login_link_sha256 = %s", (sha256_hex(body.login_link),)
        ).fetchone()
        if not member:
            return JSONResponse({"detail": "login_failed"}, status_code=401)
        token = secrets.token_urlsafe(24)
        conn.execute(
            "INSERT INTO lab_sessions (session_sha256, member_id) VALUES (%s, %s)", (sha256_hex(token), member["member_id"])
        )
    _SESSION_CACHE[sha256_hex(token)] = member["member_id"]
    resp = JSONResponse({"member_code": member["member_code"]})
    resp.set_cookie(COOKIE_NAME, token, max_age=SESSION_MAX_AGE, httponly=True, samesite="lax", path="/")
    return resp


@app.get("/mypage", response_class=HTMLResponse)
def mypage(request: Request):
    token = request.cookies.get(COOKIE_NAME)
    member = authenticate(token)
    if not member:
        return HTMLResponse("<!doctype html><html lang='ja'><body><p>ログインしてください。</p></body></html>", status_code=401)
    SESSION_RENEWER.begin(token)
    PAGE_RENDERER.load(member)
    resp = HTMLResponse(PAGE_RENDERER.render())
    SESSION_RENEWER.apply(resp)
    return resp


@app.get("/api/me")
def api_me(request: Request):
    member = authenticate(request.cookies.get(COOKIE_NAME))
    if not member:
        return login_required_json()
    return {"member_code": member["member_code"], "status": member["status"]}


@app.post("/api/purchase")
def api_purchase(request: Request, body: PurchaseIn):
    member = authenticate(request.cookies.get(COOKIE_NAME))
    if not member:
        return login_required_json()
    with get_conn() as conn:
        event = conn.execute("SELECT event_code FROM lab_events WHERE event_code = %s", (body.event_code,)).fetchone()
        if not event:
            return JSONResponse({"detail": "event_not_found"}, status_code=404)
        order = conn.execute(
            "INSERT INTO lab_orders (member_id, event_code, payment_label) VALUES (%s, %s, %s) RETURNING order_id",
            (member["member_id"], body.event_code, member["payment_label"]),
        ).fetchone()
    return {
        "order_id": order["order_id"],
        "member_code": member["member_code"],
        "event_code": body.event_code,
        "payment_label": member["payment_label"],
    }


@app.post("/api/withdraw")
def api_withdraw(request: Request):
    member = authenticate(request.cookies.get(COOKIE_NAME))
    if not member:
        return login_required_json()
    with get_conn() as conn:
        conn.execute("UPDATE lab_members SET status = 'withdrawn' WHERE member_id = %s", (member["member_id"],))
    return {"member_code": member["member_code"], "status": "withdrawn"}
