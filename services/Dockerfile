FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY web_api.py partner_api.py ./

# 非 root で動かす。秘密の値の受け渡し用ディレクトリは実行ユーザーだけが読み書きできる
RUN groupadd -r appuser && useradd -r -g appuser -s /sbin/nologin appuser \
    && mkdir -p /run/lab-secrets \
    && chown appuser:appuser /run/lab-secrets \
    && chmod 0700 /run/lab-secrets

USER appuser
EXPOSE 8000 8100
