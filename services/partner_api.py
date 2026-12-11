"""見積・申込を受け持つ連携先エンジン（教材用の架空サービス）。

X-Partner-Secret ヘッダーの秘密の値で呼び出し元を確かめる。
- 秘密の値は用途ごとに分け、起動のたびに作り直す（リポジトリ・配信物に書かない）
  - 見積用の値：共有ボリューム上のファイルだけで api に渡す。/v1/quote にしか効かない
  - 運用用の値：partner 専用のボリュームに置き、api には渡さない。/v1/applications にしか効かない
- 漏れた値は失効リスト（SHA-256）で拒否する
- 認証付きの呼び出しは許可・拒否とも partner_access_logs に記録する
  （秘密の値そのものは残さず、partner だけが持つ鍵による HMAC の指紋を残す）
"""
import hashlib
import hmac
import ipaddress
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
QUOTE_SECRET_FILE = os.environ.get("LAB_PARTNER_SECRET_FILE", "/run/lab-secrets/partner_secret")
PRIVATE_DIR = os.environ.get("LAB_PARTNER_PRIVATE_DIR", "/run/lab-private")
OPS_SECRET_FILE = os.path.join(PRIVATE_DIR, "ops_secret")
FP_KEY_FILE = os.path.join(PRIVATE_DIR, "fp_key")
ADMIN_FEE = 2200
MAX_SECRET_LEN = 256
UNIT_RE = re.compile(r"^U-\d{3}$")

# 失効リスト：配信プログラムから漏れた値の SHA-256。値そのものはコードに残さない
REVOKED_SHA256 = frozenset({"7ef14db6a326ae13116003600cedcef935168fefcc91256ae40f70b8bb8df865"})

logger = logging.getLogger("partner_engine")
app = FastAPI(title="Demo Partner Engine", docs_url=None, redoc_url=None, openapi_url=None)


def write_private(path: str, value: str) -> None:
    tmp_path = path + ".tmp"
    fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(value)
    os.replace(tmp_path, path)


def rotate_secret(path: str) -> str:
    value = secrets.token_urlsafe(32)
    write_private(path, value)
    return value


def load_or_create_fp_key() -> bytes:
    # 指紋の鍵は partner 専用のボリュームに残し、再起動の前後で記録を突き合わせられるようにする
    try:
        with open(FP_KEY_FILE, encoding="utf-8") as f:
            value = f.read().strip()
        if len(value) >= 32:
            return value.encode("utf-8")
    except OSError:
        pass
    value = secrets.token_hex(32)
    write_private(FP_KEY_FILE, value)
    return value.encode("utf-8")


QUOTE_SECRET = rotate_secret(QUOTE_SECRET_FILE)
OPS_SECRET = rotate_secret(OPS_SECRET_FILE)
FP_KEY = load_or_create_fp_key()

# 秘密の値ごとに使えるエンドポイントを限る（最小権限）
SCOPES = (
    (QUOTE_SECRET, frozenset({"/v1/quote"})),
    (OPS_SECRET, frozenset({"/v1/applications"})),
)


def fingerprint(value: str) -> str:
    return hmac.new(FP_KEY, value.encode("utf-8"), hashlib.sha256).hexdigest()[:16]


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def check_credential(endpoint: str, presented: Optional[str]) -> tuple[str, Optional[str]]:
    if not presented:
        return "denied_missing", None
    if len(presented) > MAX_SECRET_LEN:
        return "denied_invalid", fingerprint(presented[:MAX_SECRET_LEN])
    fp = fingerprint(presented)
    if hashlib.sha256(presented.encode("utf-8")).hexdigest() in REVOKED_SHA256:
        return "denied_revoked", fp
    for value, scope in SCOPES:
        if hmac.compare_digest(presented.encode("utf-8"), value.encode("utf-8")):
            return ("allowed" if endpoint in scope else "denied_scope"), fp
    return "denied_invalid", fp


def client_label(request: Request, decision: str) -> str:
    peer = request.client.host if request.client else ""
    # 許可した呼び出し元（api）が付けた元の利用者の IP だけを併記する。拒否した呼び出しの申告は信じない
    origin = request.headers.get("x-origin-client", "")
    if decision == "allowed" and origin:
        try:
            return f"{peer} origin={ipaddress.ip_address(origin)}"[:64]
        except ValueError:
            pass
    return peer[:64]


def record_access(endpoint: str, decision: str, fp: Optional[str], client_addr: str) -> bool:
    try:
        with get_conn() as conn:
            conn.execute(
                "INSERT INTO partner_access_logs (endpoint, decision, credential_fp, client_addr) "
                "VALUES (%s, %s, %s, %s)",
                (endpoint, decision, fp, client_addr),
            )
        return True
    except psycopg.Error as exc:
        logger.error("access log write failed: sqlstate=%s", getattr(exc, "sqlstate", "unknown"))
        return False


def authorize(request: Request, endpoint: str, presented: Optional[str]) -> Optional[JSONResponse]:
    """許可なら None、拒否なら返すべき応答。記録できないときは処理を止める（fail closed）。"""
    decision, fp = check_credential(endpoint, presented)
    if not record_access(endpoint, decision, fp, client_label(request, decision)):
        return JSONResponse(status_code=503, content={"error": "audit_unavailable"})
    if decision == "denied_scope":
        return JSONResponse(status_code=403, content={"error": "insufficient_scope"})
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
    # 申込者の一覧は運用用の値でしか取れない（api が持つ見積用の値では 403）
    denied = authorize(request, "/v1/applications", x_partner_secret)
    if denied is not None:
        return denied
    with get_conn() as conn:
        rows = conn.execute(
            "SELECT application_id, unit_code, applicant_name, phone, email, address, status "
            "FROM partner_applications ORDER BY application_id"
        ).fetchall()
    return {"count": len(rows), "items": rows}
