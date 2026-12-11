"""教材用の小さなイベント予約サイト（架空データ）— solution ブランチ（多層修正済み）。

画面を開くたびにサーバー側で表示内容を組み立てて送る作り。
利用者ごとの情報とログイン状態は、すべてリクエストの中のローカル変数として扱い、
リクエストの間で共有される場所（モジュールに1つだけ置いた部品のメンバー変数、
プロセス内の辞書など）には置かない。
"""
import hashlib
import html
import os
import secrets
import time
from dataclasses import dataclass
from typing import Optional

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-response-mixup-lab"
VARIANT = "hardened-solution"
COOKIE_NAME = "lab_sid"
SESSION_MAX_AGE = 3600
RECOMMEND_DELAY_SEC = 0.15  # おすすめイベントの計算を待つ時間を模した遅延（教材用。修正後も残す）

# 層3（構成層）：利用者ごとの応答は、ゲートウェイやブラウザの共有キャッシュに保存させない
PERSONAL_HEADERS = {"Cache-Control": "no-store, private", "Vary": "Cookie"}
PUBLIC_HEADERS = {"Cache-Control": "public, max-age=30"}

app = FastAPI(title="Demo Event Portal (lab)", docs_url=None, redoc_url=None, openapi_url=None)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


class LoginIn(BaseModel):
    login_link: str


class PurchaseIn(BaseModel):
    event_code: str


MEMBER_COLUMNS = "m.member_id, m.member_code, m.full_name, m.phone, m.email, m.age, m.home_area, m.payment_label, m.status"


def authenticate(token: Optional[str]) -> Optional[dict]:
    """層4（運用層）：毎回 DB で失効していないことを確かめる。プロセス内に確認済みの Cookie を保持しない。

    あわせて、発行から SESSION_MAX_AGE 秒を過ぎたセッション（Cookie の期限を延ばしても、サーバー側では
    発行時刻から数える）と、退会した会員のセッションも受け付けない。
    """
    if not token:
        return None
    with get_conn() as conn:
        return conn.execute(
            f"SELECT {MEMBER_COLUMNS} FROM lab_sessions s JOIN lab_members m ON m.member_id = s.member_id "
            "WHERE s.session_sha256 = %s AND s.revoked_at IS NULL "
            "AND s.issued_at > NOW() - make_interval(secs => %s) AND m.status = 'active'",
            (sha256_hex(token), SESSION_MAX_AGE),
        ).fetchone()


def load_recommended_events() -> list[dict]:
    with get_conn() as conn:
        rows = conn.execute("SELECT event_code, title, venue, starts_on FROM lab_events ORDER BY event_code").fetchall()
    time.sleep(RECOMMEND_DELAY_SEC)
    return rows


# ---------------------------------------------------------------------------
# 層1（応答データ層）：マイページの材料はリクエストごとに新しく作る値（変更できない dataclass）に入れ、
# 組み立ては引数だけを見る関数で行う。モジュールに1つだけ置いた部品へ会員情報を書き込まない。
# ---------------------------------------------------------------------------
@dataclass(frozen=True)
class MyPageData:
    member: dict
    orders: list
    messages: list
    recommended: list


def load_mypage_data(member: dict) -> MyPageData:
    with get_conn() as conn:
        orders = conn.execute(
            "SELECT o.order_id, o.event_code, e.title, o.payment_label FROM lab_orders o "
            "JOIN lab_events e ON e.event_code = o.event_code WHERE o.member_id = %s ORDER BY o.order_id DESC LIMIT 5",
            (member["member_id"],),
        ).fetchall()
        messages = conn.execute(
            "SELECT organizer_name, body_text FROM lab_messages WHERE member_id = %s ORDER BY message_id DESC LIMIT 3",
            (member["member_id"],),
        ).fetchall()
    return MyPageData(member=member, orders=orders, messages=messages, recommended=load_recommended_events())


def render_mypage(data: MyPageData) -> str:
    m = data.member
    e = html.escape
    orders = "".join(f"<li>{e(o['event_code'])} {e(o['title'])}（{e(o['payment_label'])}）</li>" for o in data.orders)
    msgs = "".join(f"<li>{e(x['organizer_name'])}：{e(x['body_text'])}</li>" for x in data.messages)
    recs = "".join(f"<li>{e(r['event_code'])} {e(r['title'])}／{e(r['venue'])}</li>" for r in data.recommended)
    return (
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>マイページ（デモ）</title></head><body>"
        "<h1>マイページ</h1>"
        f"<dl id='profile' data-member-code='{e(str(m['member_code']))}'>"
        f"<dt>会員番号</dt><dd>{e(str(m['member_code']))}</dd>"
        f"<dt>氏名</dt><dd>{e(str(m['full_name']))}</dd>"
        f"<dt>電話番号</dt><dd>{e(str(m['phone']))}</dd>"
        f"<dt>メールアドレス</dt><dd>{e(str(m['email']))}</dd>"
        f"<dt>年齢</dt><dd>{e(str(m['age']))}</dd>"
        f"<dt>地域</dt><dd>{e(str(m['home_area']))}</dd>"
        f"<dt>登録済みの決済手段</dt><dd>{e(str(m['payment_label']))}</dd>"
        f"<dt>状態</dt><dd>{e(str(m['status']))}</dd></dl>"
        f"<h2>購入履歴</h2><ul>{orders}</ul>"
        f"<h2>主催者とのメッセージ</h2><ul>{msgs}</ul>"
        f"<h2>おすすめのイベント</h2><ul>{recs}</ul>"
        "</body></html>"
    )


# ---------------------------------------------------------------------------
# 層2（セッション層）：Cookie の再発行には、そのリクエストを認証したときの文字列（引数）だけを使う。
# ---------------------------------------------------------------------------
def set_session_cookie(response, token: str) -> None:
    response.set_cookie(COOKIE_NAME, token, max_age=SESSION_MAX_AGE, httponly=True, samesite="lax", path="/")


def login_required_json() -> JSONResponse:
    return JSONResponse({"detail": "login_required"}, status_code=401, headers=PERSONAL_HEADERS)


@app.get("/ready")
def ready():
    with get_conn() as conn:
        cnt = conn.execute("SELECT count(*) AS cnt FROM lab_members").fetchone()["cnt"]
    return JSONResponse(
        {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "members_seeded": cnt}, headers={"Cache-Control": "no-store"}
    )


@app.get("/", response_class=HTMLResponse)
def index():
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>イベント予約（デモ）</title></head><body>"
        "<h1>イベント予約（教材用のデモ・架空データ）</h1>"
        "<p><a href='/events'>イベント一覧</a> ／ <a href='/mypage'>マイページ</a></p>"
        "<p>ログインは POST /login に JSON（{\"login_link\": \"demo-login-1001\"}）を送ります（README 参照）。</p>"
        "</body></html>",
        headers=PUBLIC_HEADERS,
    )


@app.get("/events", response_class=HTMLResponse)
def events_page():
    with get_conn() as conn:
        rows = conn.execute("SELECT event_code, title, venue, starts_on, price_yen FROM lab_events ORDER BY event_code").fetchall()
    e = html.escape
    items = "".join(
        f"<li>{e(r['event_code'])} {e(r['title'])}／{e(r['venue'])}／{r['starts_on'].isoformat()}／{r['price_yen']}円</li>" for r in rows
    )
    return HTMLResponse(
        f"<!doctype html><html lang='ja'><head><meta charset='utf-8'><title>イベント一覧（デモ）</title></head><body><h1>イベント一覧</h1><ul>{items}</ul></body></html>",
        headers=PUBLIC_HEADERS,
    )


@app.post("/login")
def login(body: LoginIn):
    with get_conn() as conn:
        member = conn.execute(
            "SELECT member_id, member_code FROM lab_members WHERE login_link_sha256 = %s AND status = 'active'",
            (sha256_hex(body.login_link),),
        ).fetchone()
        if not member:
            return JSONResponse({"detail": "login_failed"}, status_code=401, headers=PERSONAL_HEADERS)
        token = secrets.token_urlsafe(24)
        conn.execute(
            "INSERT INTO lab_sessions (session_sha256, member_id) VALUES (%s, %s)", (sha256_hex(token), member["member_id"])
        )
    resp = JSONResponse({"member_code": member["member_code"]}, headers=PERSONAL_HEADERS)
    set_session_cookie(resp, token)
    return resp


@app.get("/mypage", response_class=HTMLResponse)
def mypage(request: Request):
    token = request.cookies.get(COOKIE_NAME)
    member = authenticate(token)
    if not member:
        return HTMLResponse(
            "<!doctype html><html lang='ja'><body><p>ログインしてください。</p></body></html>", status_code=401, headers=PERSONAL_HEADERS
        )
    data = load_mypage_data(member)
    resp = HTMLResponse(render_mypage(data), headers=PERSONAL_HEADERS)
    set_session_cookie(resp, token)
    return resp


@app.get("/api/me")
def api_me(request: Request):
    member = authenticate(request.cookies.get(COOKIE_NAME))
    if not member:
        return login_required_json()
    return JSONResponse({"member_code": member["member_code"], "status": member["status"]}, headers=PERSONAL_HEADERS)


@app.post("/api/purchase")
def api_purchase(request: Request, body: PurchaseIn):
    member = authenticate(request.cookies.get(COOKIE_NAME))
    if not member:
        return login_required_json()
    with get_conn() as conn:
        event = conn.execute("SELECT event_code FROM lab_events WHERE event_code = %s", (body.event_code,)).fetchone()
        if not event:
            return JSONResponse({"detail": "event_not_found"}, status_code=404, headers=PERSONAL_HEADERS)
        order = conn.execute(
            "INSERT INTO lab_orders (member_id, event_code, payment_label) VALUES (%s, %s, %s) RETURNING order_id",
            (member["member_id"], body.event_code, member["payment_label"]),
        ).fetchone()
    return JSONResponse(
        {
            "order_id": order["order_id"],
            "member_code": member["member_code"],
            "event_code": body.event_code,
            "payment_label": member["payment_label"],
        },
        headers=PERSONAL_HEADERS,
    )


@app.post("/api/withdraw")
def api_withdraw(request: Request):
    member = authenticate(request.cookies.get(COOKIE_NAME))
    if not member:
        return login_required_json()
    with get_conn() as conn:
        conn.execute("UPDATE lab_members SET status = 'withdrawn' WHERE member_id = %s", (member["member_id"],))
    return JSONResponse({"member_code": member["member_code"], "status": "withdrawn"}, headers=PERSONAL_HEADERS)
