# Druthion One LiteLLM gateway. Build from the repo root:
#   docker build -t druthion-litellm -f litellm/Dockerfile litellm/
# ⚠️ PIN THE VERSION. Set LITELLM_VERSION to a specific released tag you have tested
#    (see https://github.com/BerriAI/litellm/releases); "main-stable" moves under you.
ARG LITELLM_VERSION=main-stable
FROM ghcr.io/berriai/litellm:${LITELLM_VERSION}

WORKDIR /app
COPY config.yaml /app/config.yaml

# Cloud Run supplies PORT; locally it is 4000.
ENV PORT=4000
EXPOSE 4000
# ⚠️ The base image already declares ENTRYPOINT ["litellm"]. A `CMD ["sh","-c",...]` would therefore run
#    `litellm sh -c ...` and exit 2 ("Unknown command: sh"). Override the entrypoint instead, so the shell
#    expands ${PORT} (Cloud Run injects it) before litellm starts.
ENTRYPOINT ["sh", "-c", "exec litellm --config /app/config.yaml --port ${PORT} --host 0.0.0.0"]
