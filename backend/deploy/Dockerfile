# Druthion One backend: the documented API (app/api) and the AI routes (app/ai). Build from the repo root:
#   docker build -t druthion-backend -f backend/deploy/Dockerfile backend/
# (the build context is backend/, so `app` and `pyproject.toml` are where the COPY lines expect them)
# Cloud Run supplies PORT; ANTHROPIC_API_KEY and SUPABASE_* come from the service's env/secrets.
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /srv

COPY pyproject.toml ./
COPY app ./app
RUN pip install --no-cache-dir .

RUN useradd --system --uid 10001 backend
USER backend

# production: no localhost origin is accepted, and /docs and /openapi.json are not served.
ENV AI_ENV=production
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=3s CMD python -c "import urllib.request,os;urllib.request.urlopen(f'http://127.0.0.1:{os.environ.get(\"PORT\",\"8080\")}/health')" || exit 1
CMD ["sh", "-c", "exec uvicorn --factory app.main:create_app --host 0.0.0.0 --port ${PORT:-8080}"]
