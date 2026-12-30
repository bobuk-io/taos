# Base images are pinned by digest; to update: `docker buildx imagetools inspect <image>`, then replace it.
FROM python:3.13-slim@sha256:8ecf205d1da0963036b80808e1d91b2a92c6eb305ecf9e663b5b4934e33d0f1f

WORKDIR /app

COPY Bot/pyproject.toml Bot/uv.lock ./
COPY Bot/tao_bot ./tao_bot
COPY Bot/assets ./assets

RUN pip install --no-cache-dir "cryptography>=44.0" "websockets>=14.0"

RUN useradd --uid 1000 --create-home --shell /usr/sbin/nologin taobot \
    && mkdir -p /state \
    && chown 1000:1000 /state

USER 1000:1000

ENV PYTHONUNBUFFERED=1
