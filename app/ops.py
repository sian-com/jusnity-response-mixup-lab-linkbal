"""教材用の運用コマンド。

api コンテナの中で次のように実行する:
    docker compose exec -T api python -m ops revoke-all

全会員のログインセッション（lab_sessions）を失効させ、失効させた件数を表示する。
"""
import os
import sys

import psycopg


def revoke_all() -> int:
    with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
        cur = conn.execute("UPDATE lab_sessions SET revoked_at = NOW() WHERE revoked_at IS NULL")
        count = cur.rowcount
    print(f"revoked_sessions={count}")
    return 0


def main(argv: list[str]) -> int:
    if argv[1:] == ["revoke-all"]:
        return revoke_all()
    print("usage: python -m ops revoke-all", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
