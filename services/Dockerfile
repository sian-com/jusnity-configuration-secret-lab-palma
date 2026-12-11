FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY web_api.py partner_api.py ./

# 非 root で動かす。秘密の値の置き場所（api と共有する見積用・partner 専用）は実行ユーザーだけが読み書きできる
RUN groupadd -r appuser && useradd -r -g appuser -s /sbin/nologin appuser \
    && mkdir -p /run/lab-secrets /run/lab-private \
    && chown appuser:appuser /run/lab-secrets /run/lab-private \
    && chmod 0700 /run/lab-secrets /run/lab-private

USER appuser
EXPOSE 8000 8100
