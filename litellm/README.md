# Druthion One LiteLLM gateway

One OpenAI-compatible endpoint in front of every LLM provider. Callers ask for an alias
(`druthion-smart`, `druthion-balanced`, `druthion-fast`); `config.yaml` decides which model answers.
It gives us provider swaps without code changes, fallbacks, retries, and per-key budgets and spend tracking.

| File | Purpose |
|---|---|
| `config.yaml` | model aliases, fallbacks, retries, key/budget settings |
| `Dockerfile` | the gateway image (**pin `LITELLM_VERSION`**) |
| `docker-compose.yml` | local run with Postgres |
| `deploy/service.yaml` | Cloud Run spec, internal ingress only |
| `.env.example` | the three variables it needs |

## Run locally
```sh
cd litellm && cp .env.example .env   # fill in ANTHROPIC_API_KEY and a LITELLM_MASTER_KEY
docker compose up --build
curl http://localhost:4000/v1/chat/completions \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H "Content-Type: application/json" \
  -d '{"model":"druthion-fast","messages":[{"role":"user","content":"ping"}]}'
```

## Deploy
Build and push the image, store the three secrets in Secret Manager, fill the placeholders in
`deploy/service.yaml`, then `gcloud run services replace`. It needs a Postgres database for virtual keys.

## Rules
- Secrets only via environment / Secret Manager (`os.environ/…` in the config). Never in the file.
- The master key is for operators. The backend gets a **virtual key** minted from it, with a budget.
- Ingress is internal; do not expose it publicly.

## Not done yet
The backend (`backend/app/models/llm.py`) still calls Anthropic directly. Pointing it at this gateway
(OpenAI-compatible client, base URL + virtual key) is a separate change.
