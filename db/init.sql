-- 教材用の架空データだけを入れる（実在の人物・会社・サービスとは関係ありません）
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

CREATE TABLE lab_members (
    member_id INTEGER PRIMARY KEY,
    member_code TEXT UNIQUE NOT NULL,
    -- ログインIDやパスワードは持たない。教材ではログイン用リンクの文字列の SHA-256 だけを保存する
    login_link_sha256 TEXT UNIQUE NOT NULL,
    full_name TEXT NOT NULL,
    phone TEXT NOT NULL,
    email TEXT NOT NULL,
    age INTEGER NOT NULL CHECK (age BETWEEN 18 AND 120),
    home_area TEXT NOT NULL,
    -- 決済手段の表示名だけ（架空）。カード番号などの決済情報は持たない
    payment_label TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'withdrawn'))
);

INSERT INTO lab_members (member_id, member_code, login_link_sha256, full_name, phone, email, age, home_area, payment_label) VALUES
    (1001, 'M-1001', encode(sha256(convert_to('demo-login-1001', 'UTF8')), 'hex'), '山田 太郎', '090-0000-0011', 'm1001.demo@example.invalid', 34, '東京都サンプル区', '架空カード ****0011'),
    (1002, 'M-1002', encode(sha256(convert_to('demo-login-1002', 'UTF8')), 'hex'), '佐藤 花子', '090-0000-0022', 'm1002.demo@example.invalid', 29, '東京都サンプル区', '架空カード ****0022'),
    (1003, 'M-1003', encode(sha256(convert_to('demo-login-1003', 'UTF8')), 'hex'), '鈴木 一郎', '090-0000-0033', 'm1003.demo@example.invalid', 41, '東京都サンプル区', '架空カード ****0033'),
    (1004, 'M-1004', encode(sha256(convert_to('demo-login-1004', 'UTF8')), 'hex'), '高橋 美咲', '090-0000-0044', 'm1004.demo@example.invalid', 26, '東京都サンプル区', '架空カード ****0044'),
    (1005, 'M-1005', encode(sha256(convert_to('demo-login-1005', 'UTF8')), 'hex'), '田中 健太', '090-0000-0055', 'm1005.demo@example.invalid', 38, '東京都サンプル区', '架空カード ****0055'),
    (1006, 'M-1006', encode(sha256(convert_to('demo-login-1006', 'UTF8')), 'hex'), '伊藤 彩', '090-0000-0066', 'm1006.demo@example.invalid', 31, '東京都サンプル区', '架空カード ****0066'),
    (1007, 'M-1007', encode(sha256(convert_to('demo-login-1007', 'UTF8')), 'hex'), '渡辺 翔', '090-0000-0077', 'm1007.demo@example.invalid', 27, '東京都サンプル区', '架空カード ****0077'),
    (1008, 'M-1008', encode(sha256(convert_to('demo-login-1008', 'UTF8')), 'hex'), '中村 結衣', '090-0000-0088', 'm1008.demo@example.invalid', 33, '東京都サンプル区', '架空カード ****0088'),
    (1009, 'M-1009', encode(sha256(convert_to('demo-login-1009', 'UTF8')), 'hex'), '小林 大輔', '090-0000-0099', 'm1009.demo@example.invalid', 45, '東京都サンプル区', '架空カード ****0099'),
    (1010, 'M-1010', encode(sha256(convert_to('demo-login-1010', 'UTF8')), 'hex'), '加藤 真央', '090-0000-0010', 'm1010.demo@example.invalid', 24, '東京都サンプル区', '架空カード ****0010');

CREATE TABLE lab_sessions (
    session_id SERIAL PRIMARY KEY,
    -- ログイン状態を証明する文字列（Cookie の値）そのものは保存せず、SHA-256 だけを保存する
    session_sha256 TEXT UNIQUE NOT NULL,
    member_id INTEGER NOT NULL REFERENCES lab_members(member_id),
    issued_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    revoked_at TIMESTAMPTZ
);

CREATE TABLE lab_events (
    event_code TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    venue TEXT NOT NULL,
    starts_on DATE NOT NULL,
    price_yen INTEGER NOT NULL CHECK (price_yen >= 0)
);

INSERT INTO lab_events (event_code, title, venue, starts_on, price_yen) VALUES
    ('EV-01', '週末ボードゲーム交流会（架空）', '東京都サンプル区 サンプル会館 2階', '2026-12-19', 3000),
    ('EV-02', '朝の公園ウォーキング会（架空）', '東京都サンプル区 サンプル中央公園', '2026-12-20', 1500),
    ('EV-03', '料理教室で交流する会（架空）', '東京都サンプル区 サンプルキッチン', '2026-12-26', 4500);

CREATE TABLE lab_orders (
    order_id SERIAL PRIMARY KEY,
    member_id INTEGER NOT NULL REFERENCES lab_members(member_id),
    event_code TEXT NOT NULL REFERENCES lab_events(event_code),
    payment_label TEXT NOT NULL,
    ordered_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

INSERT INTO lab_orders (member_id, event_code, payment_label)
SELECT member_id, 'EV-0' || ((member_id % 3) + 1), payment_label FROM lab_members;

CREATE TABLE lab_messages (
    message_id SERIAL PRIMARY KEY,
    member_id INTEGER NOT NULL REFERENCES lab_members(member_id),
    organizer_name TEXT NOT NULL,
    body_text TEXT NOT NULL,
    sent_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

INSERT INTO lab_messages (member_id, organizer_name, body_text)
SELECT member_id, 'サンプル企画室（架空の主催者）', full_name || ' 様　ご参加ありがとうございます。当日の集合場所は受付でご案内します（架空のメッセージ）。'
FROM lab_members;

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

GRANT SELECT ON lab_members, lab_sessions, lab_events, lab_orders, lab_messages TO lab_app;
GRANT UPDATE (status) ON lab_members TO lab_app;
-- 挿入は、アプリが実際に書く列だけに絞る（発行日時 issued_at・失効日時 revoked_at・注文日時 ordered_at は既定値に任せる）
GRANT INSERT (session_sha256, member_id) ON lab_sessions TO lab_app;
GRANT INSERT (member_id, event_code, payment_label) ON lab_orders TO lab_app;
GRANT UPDATE (revoked_at) ON lab_sessions TO lab_app;
GRANT USAGE, SELECT ON SEQUENCE lab_sessions_session_id_seq, lab_orders_order_id_seq TO lab_app;
