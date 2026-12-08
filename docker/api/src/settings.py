from functools import lru_cache
from os import environ
from pathlib import Path

from pydantic import AnyHttpUrl, Field, model_validator
from pydantic_settings import BaseSettings


class Settings(BaseSettings):
    public_url: AnyHttpUrl = Field()

    auth_audience: str = Field()
    auth_issuer_url: AnyHttpUrl = Field()
    # More accepted token issuers, comma-separated, for a host name move (the core host on a VPS, #125 step 7): tokens
    # of the old Keycloak name stay valid until they expire. Same Keycloak keys and audience; empty: only AUTH_ISSUER_URL.
    auth_extra_issuer_urls: str = ""
    # More accepted token audiences, comma-separated (user tokens only; device tokens keep AUTH_AUDIENCE). The dev
    # site (#682) accepts its own page client's audience (placeframe-api-dev) and the prod one (agents, map updater).
    auth_extra_audiences: str = ""
    # The site of this API (#682): "prod" (default) or "dev". On dev, a user token passes only with the realm role
    # DEV_ADMIN_ROLE or from a client of DEV_SERVICE_CLIENTS; device tokens are refused (403).
    pf_site: str = "prod"
    dev_admin_role: str = "placeframe-admin"
    dev_service_clients: str = "placeframe-agents"
    auth_url: AnyHttpUrl = Field()
    auth_token_url: AnyHttpUrl = Field()
    auth_certs_url: AnyHttpUrl = Field()

    postgres_host: str = Field()
    database_name: str = Field()
    database_api_user: str = Field()
    database_api_user_password: str = Field()
    database_auth_user: str = Field()
    database_auth_user_password: str = Field()
    database_orchestration_user: str = Field()
    database_orchestration_user_password: str = Field()

    minio_endpoint_url: AnyHttpUrl | None = None
    minio_access_key: str | None = None
    minio_secret_key: str | None = None
    # Object reads from Cloudflare R2 first (stores.py); empty: only MinIO.
    r2_read_endpoint_url: AnyHttpUrl | None = None
    r2_read_access_key: str | None = None
    r2_read_secret_key: str | None = None
    r2_read_buckets: str = "dev-reconstructions=pf-maps,dev-captures=pf-captures"
    # Writes and deletes to R2 first, MinIO as a mirror (stores.py R2FirstStore).
    r2_write: bool = False

    localizer_container_url: AnyHttpUrl = Field()
    # Sent as X-PF-Localizer when LOCALIZER_CONTAINER_URL is the edge GPU pool (Worker path /edge/localizer).
    localizer_secret: str | None = None
    loki_url: AnyHttpUrl = Field()

    reconstructions_bucket: str = Field(...)

    # Device tokens (device_auth.py): HS512 keys "kid:secret[,kid:secret...]" (the first one signs; all verify), in
    # DEVICE_TOKEN_SECRET or in the file DEVICE_TOKEN_SECRET_FILE. Without a key, pairing and device tokens are off.
    device_token_secret: str | None = None
    device_token_secret_file: Path | None = None
    # The read-only Keycloak service account (realm-management view-users) that tells whether a device's owner is
    # disabled: a file with PLACEFRAME_CLIENT_ID= and PLACEFRAME_CLIENT_SECRET= lines. Without it the check is off.
    keycloak_users_client_file: Path | None = None

    # AUTH_ISSUER_URL first, then AUTH_EXTRA_ISSUER_URLS; no trailing slash differences, no duplicates. Empty in
    # codegen (model_construct: no fields set).
    def accepted_issuers(self) -> list[str]:
        out: list[str] = []
        urls = [getattr(self, "auth_issuer_url", ""), *getattr(self, "auth_extra_issuer_urls", "").split(",")]
        for url in map(str, urls):
            url = url.strip().rstrip("/")
            if url and url not in out:
                out.append(url)
        return out

    # AUTH_AUDIENCE first, then AUTH_EXTRA_AUDIENCES; no duplicates.
    def accepted_audiences(self) -> list[str]:
        out: list[str] = []
        for aud in [getattr(self, "auth_audience", ""), *getattr(self, "auth_extra_audiences", "").split(",")]:
            aud = aud.strip()
            if aud and aud not in out:
                out.append(aud)
        return out

    def is_dev_site(self) -> bool:
        return getattr(self, "pf_site", "prod") == "dev"

    @model_validator(mode="after")
    def check_site(self):
        if self.pf_site not in ("prod", "dev"):
            raise ValueError(f"PF_SITE={self.pf_site!r}: must be prod or dev")
        return self

    @model_validator(mode="after")
    def check_storage_config(self):
        using_minio = self.minio_endpoint_url is not None
        creds_provided = self.minio_access_key and self.minio_secret_key

        if using_minio and not creds_provided:
            raise ValueError("MINIO_ACCESS_KEY and MINIO_SECRET_KEY are required when MINIO_ENDPOINT_URL is set.")

        return self


@lru_cache()
def get_settings() -> Settings:
    if environ.get("CODEGEN"):
        return Settings.model_construct()

    return Settings.model_validate({})
