"""申込画面の API（教材用の架空サービス）。

ブラウザからの見積依頼を受け、サーバー側で連携先エンジン（partner_api.py）へ中継する。
"""
import json
import os
import re
import urllib.error
import urllib.request
from typing import Any

import psycopg
from fastapi import Body, FastAPI, Request
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row

DATABASE_URL = os.environ["DATABASE_URL"]
PARTNER_URL = os.environ.get("LAB_PARTNER_URL", "http://partner:8100")
SECRET_FILE = os.environ.get("LAB_PARTNER_SECRET_FILE", "/run/lab-secrets/partner_secret")
VARIANT = "hardened-solution"

UNIT_RE = re.compile(r"^U-\d{3}$")

app = FastAPI(title="Demo Unit Booking API", docs_url=None, redoc_url=None, openapi_url=None)


def partner_secret() -> str:
    # 連携先の秘密の値はサーバー側だけが持つ。partner が起動ごとに作り直した見積用の値を共有ボリュームから毎回読む
    # （この値は /v1/quote にしか効かない。申込者の一覧を取る運用用の値は api に渡されない）
    try:
        with open(SECRET_FILE, encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def bad_request() -> JSONResponse:
    return JSONResponse(status_code=400, content={"detail": "invalid_quote_request"})


@app.get("/ready")
def ready():
    with get_conn() as conn:
        cnt = conn.execute("SELECT count(*) AS c FROM storage_units WHERE is_published").fetchone()["c"]
    return {"status": "ok", "service": "jusnity-lab-unit-booking", "variant": VARIANT, "published_units": cnt}


@app.get("/api/public/units")
def public_units():
    with get_conn() as conn:
        rows = conn.execute(
            "SELECT unit_code, site_name, size_label, monthly_fee FROM storage_units "
            "WHERE is_published ORDER BY unit_code"
        ).fetchall()
    return {"count": len(rows), "items": rows}


def call_partner_quote(unit_code: str, months: int, origin: str) -> tuple[int, Any]:
    secret = partner_secret()
    if not secret:
        return -1, None
    body = json.dumps({"unit_code": unit_code, "months": months}).encode("utf-8")
    req = urllib.request.Request(
        f"{PARTNER_URL}/v1/quote",
        data=body,
        method="POST",
        headers={"Content-Type": "application/json", "X-Partner-Secret": secret, "X-Origin-Client": origin},
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        return e.code, None
    except Exception:
        return -1, None


@app.post("/api/public/quote")
def public_quote(request: Request, payload: Any = Body(default=None)):
    if not isinstance(payload, dict):
        return bad_request()
    unit_code = payload.get("unit_code")
    months = payload.get("months")
    if not isinstance(unit_code, str) or not UNIT_RE.fullmatch(unit_code):
        return bad_request()
    if not isinstance(months, int) or isinstance(months, bool) or not 1 <= months <= 24:
        return bad_request()

    # gateway が付けた元の利用者の IP（gateway だけが api に届くので、上書きされた値を使う）
    origin = request.headers.get("x-real-ip", "")[:64]
    status, quote = call_partner_quote(unit_code, months, origin)
    if status == 404:
        return JSONResponse(status_code=404, content={"detail": "unit_not_found"})
    if status != 200 or not isinstance(quote, dict):
        return JSONResponse(status_code=502, content={"detail": "quote_unavailable"})
    return {
        "unit_code": unit_code,
        "months": months,
        "monthly_fee": quote.get("monthly_fee"),
        "admin_fee": quote.get("admin_fee"),
        "total": quote.get("total"),
        "quote_ref": quote.get("quote_ref"),
    }
