FROM python:3.13-slim AS base
ENV PYTHONUNBUFFERED=1 PN_DEBUG=0 \
    UV_LINK_MODE=copy
WORKDIR /app

RUN apt-get update && apt-get install -y --no-install-recommends libargon2-1 libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/*

COPY pyproject.toml uv.lock ./
RUN pip install --no-cache-dir uv && uv sync --frozen --no-dev --no-install-project

COPY pnserver ./pnserver
COPY core ./core
COPY manage.py ./
COPY docker-entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

RUN PN_SECRET_KEY=*** uv run python manage.py collectstatic --noinput && \
    adduser --disabled-password --no-create-home pnuser && mkdir -p /data /tmp/uv-cache && chown pnuser /data && chown -R pnuser /app/.venv /tmp/uv-cache
USER pnuser
ENV UV_CACHE_DIR=/tmp/uv-cache
VOLUME /data
EXPOSE 8000
ENTRYPOINT ["/entrypoint.sh"]
CMD ["uv","run","uvicorn","pnserver.asgi:application","--host","0.0.0.0","--port","8000","--workers","1","--threads","8","--proxy-headers","--forwarded-allow-ips","*"]
