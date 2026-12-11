"""見積・申込を受け持つ連携先エンジン（教材用の架空サービス）。

X-Partner-Secret ヘッダーの秘密の値で呼び出し元を確かめる。
"""
import os
import re
from typing import Any, Optional

import psycopg
from fastapi import Body, FastAPI, Header
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row

DATABASE_URL = os.environ["DATABASE_URL"]
ADMIN_FEE = 2200
UNIT_RE = re.compile(r"^U-\d{3}$")

app = FastAPI(title="Demo Partner Engine", docs_url=None, redoc_url=None, openapi_url=None)


def accepted_secret() -> str:
    # main：受け付ける秘密の値は docker-compose.yml の固定値のまま（漏れた後も作り直していない）
    return os.environ.get("LAB_PARTNER_SECRET", "")


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def unauthorized() -> JSONResponse:
    return JSONResponse(status_code=401, content={"error": "invalid_credentials"})


def is_authorized(presented: Optional[str]) -> bool:
    expected = accepted_secret()
    return bool(expected) and presented == expected


@app.get("/healthz")
def healthz():
    return {"status": "ok", "service": "jusnity-lab-partner-engine"}


@app.post("/v1/quote")
def quote(payload: Any = Body(default=None), x_partner_secret: Optional[str] = Header(default=None)):
    # main：アクセス記録（partner_access_logs）を書かない
    if not is_authorized(x_partner_secret):
        return unauthorized()
    if not isinstance(payload, dict):
        return JSONResponse(status_code=400, content={"error": "invalid_request"})
    unit_code = payload.get("unit_code")
    months = payload.get("months")
    if not isinstance(unit_code, str) or not UNIT_RE.fullmatch(unit_code):
        return JSONResponse(status_code=400, content={"error": "invalid_request"})
    if not isinstance(months, int) or isinstance(months, bool) or not 1 <= months <= 24:
        return JSONResponse(status_code=400, content={"error": "invalid_request"})
    with get_conn() as conn:
        row = conn.execute(
            "SELECT monthly_fee FROM storage_units WHERE unit_code = %s AND is_published",
            (unit_code,),
        ).fetchone()
    if row is None:
        return JSONResponse(status_code=404, content={"error": "unit_not_found"})
    monthly_fee = row["monthly_fee"]
    return {
        "unit_code": unit_code,
        "months": months,
        "monthly_fee": monthly_fee,
        "admin_fee": ADMIN_FEE,
        "total": monthly_fee * months + ADMIN_FEE,
        "quote_ref": f"Q-{unit_code}-{months:02d}",
    }


@app.get("/v1/applications")
def applications(x_partner_secret: Optional[str] = Header(default=None)):
    # 秘密の値さえ合えば、申込者の個人情報（架空）を一覧で返す
    if not is_authorized(x_partner_secret):
        return unauthorized()
    with get_conn() as conn:
        rows = conn.execute(
            "SELECT application_id, unit_code, applicant_name, phone, email, address, status "
            "FROM partner_applications ORDER BY application_id"
        ).fetchall()
    return {"count": len(rows), "items": rows}
