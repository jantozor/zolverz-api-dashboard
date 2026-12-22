FROM python:3.14-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

# Only db-copy needs pg_dump, pg_restore and psql.
ARG PG_CLIENT=0
ARG PG_CLIENT_VERSION=18
RUN if [ "$PG_CLIENT" = "1" ]; then \
      apt-get update && apt-get install -y --no-install-recommends ca-certificates curl gnupg \
      && curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /usr/share/keyrings/pgdg.gpg \
      && echo "deb [signed-by=/usr/share/keyrings/pgdg.gpg] https://apt.postgresql.org/pub/repos/apt $(. /etc/os-release && echo $VERSION_CODENAME)-pgdg main" > /etc/apt/sources.list.d/pgdg.list \
      && apt-get update && apt-get install -y --no-install-recommends postgresql-client-${PG_CLIENT_VERSION} \
      && rm -rf /var/lib/apt/lists/*; \
    fi

# Dependencies first, so code changes don't reinstall packages
COPY requirements.txt .
RUN pip install -r requirements.txt

# Copy the application files allowed by .dockerignore.
COPY . .

RUN useradd --create-home --uid 10001 appuser
USER appuser

EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=4)"]

# X-Forwarded-For/-Proto are trusted only from the addresses in FORWARDED_ALLOW_IPS (uvicorn reads it from
# the environment, e.g. from .env): your reverse proxy's address or its Docker network, e.g. 172.18.0.0/16.
# Without it only 127.0.0.1 is trusted, never any client. JZ_Rev02 confirm proxyheaders uvicron and allowed IPS
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000", "--proxy-headers"]
