"""見積・申込を受け持つ連携先エンジン（教材用の架空サービス）。

X-Partner-Secret ヘッダーの秘密の値で呼び出し元を確かめる。
- 秘密の値は起動のたびに作り直し、共有ボリューム上のファイルだけで api に渡す（リポジトリ・配信物に書かない）
- 漏れた値は失効リスト（指紋）で拒否する
- 認証付きの呼び出しは許可・拒否とも partner_access_logs に記録する（秘密の値そのものは残さない）
"""
import hashlib
import hmac
import logging
import os
import re
import secrets
from typing import Any, Optional

import psycopg
from fastapi import Body, FastAPI, Header, Request
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row

DATABASE_URL = os.environ["DATABASE_URL"]
SECRET_FILE = os.environ.get("LAB_PARTNER_SECRET_FILE", "/run/lab-secrets/partner_secret")
ADMIN_FEE = 2200
MAX_SECRET_LEN = 256
UNIT_RE = re.compile(r"^U-\d{3}$")

# 失効リスト：配信プログラムから漏れた値の指紋（SHA-256 の先頭16桁）。値そのものはコードに残さない
REVOKED_FINGERPRINTS = frozenset({"7ef14db6a326ae13"})

logger = logging.getLogger("partner_engine")
app = FastAPI(title="Demo Partner Engine", docs_url=None, redoc_url=None, openapi_url=None)


def fingerprint(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()[:16]


def rotate_secret_on_startup() -> str:
    value = secrets.token_urlsafe(32)
    tmp_path = SECRET_FILE + ".tmp"
    fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(value)
    os.replace(tmp_path, SECRET_FILE)
    return value


CURRENT_SECRET = rotate_secret_on_startup()


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def check_credential(presented: Optional[str]) -> tuple[str, Optional[str]]:
    if not presented:
        return "denied_missing", None
    if len(presented) > MAX_SECRET_LEN:
        return "denied_invalid", fingerprint(presented[:MAX_SECRET_LEN])
    fp = fingerprint(presented)
    if fp in REVOKED_FINGERPRINTS:
        return "denied_revoked", fp
    if hmac.compare_digest(presented.encode("utf-8"), CURRENT_SECRET.encode("utf-8")):
        return "allowed", fp
    return "denied_invalid", fp


def record_access(endpoint: str, decision: str, fp: Optional[str], client_addr: Optional[str]) -> bool:
    try:
        with get_conn() as conn:
            conn.execute(
                "INSERT INTO partner_access_logs (endpoint, decision, credential_fp, client_addr) "
                "VALUES (%s, %s, %s, %s)",
                (endpoint, decision, fp, (client_addr or "")[:64]),
            )
        return True
    except psycopg.Error as exc:
        logger.error("access log write failed: sqlstate=%s", getattr(exc, "sqlstate", "unknown"))
        return False


def authorize(request: Request, endpoint: str, presented: Optional[str]) -> Optional[JSONResponse]:
    """許可なら None、拒否なら返すべき応答。記録できないときは処理を止める（fail closed）。"""
    decision, fp = check_credential(presented)
    client = request.client.host if request.client else None
    if not record_access(endpoint, decision, fp, client):
        return JSONResponse(status_code=503, content={"error": "audit_unavailable"})
    if decision != "allowed":
        return JSONResponse(status_code=401, content={"error": "invalid_credentials"})
    return None


@app.get("/healthz")
def healthz():
    return {"status": "ok", "service": "jusnity-lab-partner-engine"}


@app.post("/v1/quote")
def quote(
    request: Request,
    payload: Any = Body(default=None),
    x_partner_secret: Optional[str] = Header(default=None),
):
    denied = authorize(request, "/v1/quote", x_partner_secret)
    if denied is not None:
        return denied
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
def applications(request: Request, x_partner_secret: Optional[str] = Header(default=None)):
    denied = authorize(request, "/v1/applications", x_partner_secret)
    if denied is not None:
        return denied
    with get_conn() as conn:
        rows = conn.execute(
            "SELECT application_id, unit_code, applicant_name, phone, email, address, status "
            "FROM partner_applications ORDER BY application_id"
        ).fetchall()
    return {"count": len(rows), "items": rows}
