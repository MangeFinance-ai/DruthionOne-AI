from functools import lru_cache
from pathlib import Path
from typing import Literal

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict

# backend/ — where .env lives (this file is backend/app/core/config.py).
SERVICE_ROOT = Path(__file__).resolve().parents[2]

Effort = Literal["low", "medium", "high", "xhigh", "max"]


class Settings(BaseSettings):
    """
    Everything the service reads from its environment.

    ⚠️ THERE IS NO SERVICE-ROLE KEY HERE, AND THERE MUST NEVER BE ONE.
       Every database read is sent with the signed-in user's own access token and the
       public anon key, so Row Level Security and the admin.fn_* guards decide what comes
       back — exactly as they do for the browser. If an agent seems to need more than the
       user's own token can see, the answer is "the user cannot see that", not a key.

    ⚠️ ANTHROPIC_API_KEY is read by the Anthropic SDK from the environment and is
       deliberately not a field: it must never be echoed back by a settings dump.
    """

    model_config = SettingsConfigDict(env_file=SERVICE_ROOT / ".env", env_file_encoding="utf-8", extra="ignore")

    environment: str = Field(default="development", alias="AI_ENV")

    supabase_url: str = Field(alias="SUPABASE_URL")
    supabase_anon_key: str = Field(alias="SUPABASE_ANON_KEY")

    # ⚠️ PREFIXED AI_. Claude Code exports CLAUDE_EFFORT into every process it starts,
    #    which silently overrode the chatbot's effort until its settings were renamed.
    claude_model: str = Field(default="claude-opus-5-5", alias="AI_CLAUDE_MODEL")
    # Set explicitly so a model change can't silently change how hard each task thinks.
    # Drafting a short email is light work; reading a scanned document is not.
    draft_effort: Effort = Field(default="low", alias="AI_DRAFT_EFFORT")
    extract_effort: Effort = Field(default="medium", alias="AI_EXTRACT_EFFORT")
    # Picking one of six reports and naming a period is a classification, not a reading task.
    propose_effort: Effort = Field(default="low", alias="AI_PROPOSE_EFFORT")
    # Thinking is always on for Opus 5.5 and counts against this budget.
    claude_max_tokens: int = Field(default=8000, alias="AI_CLAUDE_MAX_TOKENS")

    # Browser origins allowed to call the service. Comma separated.
    allowed_origins: str = Field(default="http://localhost:5173", alias="AI_ALLOWED_ORIGINS")

    # MFIN-8002 in the error registry: 30 requests/minute/user.
    rate_limit_per_minute: int = Field(default=30, alias="AI_RATE_LIMIT_PER_MINUTE")

    # The edge's JWT check (ai/security/auth.py). The issuer a token must name; by default
    # the project's own Auth server, which is what Supabase puts in `iss`. Set it only for a
    # custom Auth domain.
    jwt_issuer: str | None = Field(default=None, alias="EDGE_JWT_ISSUER")
    # Accept tokens signed with the legacy shared secret (HS256), by asking Supabase Auth.
    # Turn off once the project has moved to asymmetric signing keys and the legacy secret
    # is revoked: then only tokens verifiable against the published keys get through.
    jwt_legacy_fallback: bool = Field(default=True, alias="EDGE_JWT_LEGACY_FALLBACK")

    # Uploaded files (remittance advice). Held in memory for one request, never written.
    max_file_bytes: int = Field(default=10 * 1024 * 1024, alias="AI_MAX_FILE_BYTES")

    @property
    def origins(self) -> list[str]:
        return [o.strip() for o in self.allowed_origins.split(",") if o.strip()]

    def validate_for_startup(self) -> None:
        if self.environment != "development" and any("localhost" in o for o in self.origins):
            raise RuntimeError("A localhost origin is configured outside development.")


@lru_cache
def get_settings() -> Settings:
    return Settings()  # type: ignore[call-arg]
