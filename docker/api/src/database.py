from __future__ import annotations

import os
from typing import Any, AsyncGenerator, cast
from uuid import UUID

from datamodels.auth_tables import User
from litestar import Request
from litestar.exceptions import NotAuthorizedException, PermissionDeniedException
from sqlalchemy import func, text
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine

from .settings import get_settings

if os.environ.get("CODEGEN"):

    async def get_session(request: Request[str, dict[str, Any], Any]) -> AsyncGenerator[AsyncSession]:
        yield AsyncSession()

    async def get_worker_session(request: Request[str, dict[str, Any], Any]) -> AsyncGenerator[AsyncSession]:
        yield AsyncSession()

    def auth_session() -> AsyncSession:
        return AsyncSession()

    def orchestration_session() -> AsyncSession:
        return AsyncSession()

else:
    settings = get_settings()

    ApiSessionLocal = async_sessionmaker(
        create_async_engine(
            f"postgresql+psycopg://{settings.database_api_user}:{settings.database_api_user_password}@{settings.postgres_host}:5432/{settings.database_name}",
            future=True,
            echo=False,
            pool_pre_ping=True,
        ),
        expire_on_commit=False,
        class_=AsyncSession,
    )

    AuthSessionLocal = async_sessionmaker(
        create_async_engine(
            f"postgresql+psycopg://{settings.database_auth_user}:{settings.database_auth_user_password}@{settings.postgres_host}:5432/{settings.database_name}",
            future=True,
            echo=False,
            pool_pre_ping=True,
        ),
        expire_on_commit=False,
        class_=AsyncSession,
    )

    OrchestrationSessionLocal = async_sessionmaker(
        create_async_engine(
            f"postgresql+psycopg://{settings.database_orchestration_user}:{settings.database_orchestration_user_password}@{settings.postgres_host}:5432/{settings.database_name}",
            future=True,
            echo=False,
            pool_pre_ping=True,
        ),
        expire_on_commit=False,
        class_=AsyncSession,
    )

    # A session of the auth role, for the requests without a user (device pairing and device tokens: the functions
    # auth.device_* of database/51_devices.sql).
    def auth_session() -> AsyncSession:
        return AuthSessionLocal()

    # A session of the orchestration role (all tenants), for the queue position of a queued reconstruction: the jobs
    # ahead of it and the builds that hold the workers belong to any tenant. Only counts and progress leave it.
    def orchestration_session() -> AsyncSession:
        return OrchestrationSessionLocal()

    async def get_session(request: Request[str, dict[str, Any], Any]) -> AsyncGenerator[AsyncSession]:
        claims = request.auth

        if claims and claims.get("azp") == "placeframe-worker":
            async with OrchestrationSessionLocal() as session, session.begin():
                yield session
            return

        user_id = cast(str | None, claims.get("sub"))

        if not user_id:
            raise NotAuthorizedException("Missing subject claim when creating database session")

        # JIT create user record if it doesn't exist
        async with AuthSessionLocal() as auth_session, auth_session.begin():
            await auth_session.execute(insert(User).values(id=user_id).on_conflict_do_nothing())

        # A token may name a tenant other than the caller's personal one (claim placeframe_tenant, e.g. set by a
        # Keycloak mapper on a service-account client). It is honored only if the caller is a member of that tenant.
        tenant_claim = claims.get("placeframe_tenant")
        try:
            tenant_id = UUID(tenant_claim) if isinstance(tenant_claim, str) and tenant_claim else None
        except ValueError:
            raise NotAuthorizedException("Malformed placeframe_tenant claim")

        async with ApiSessionLocal() as api_session, api_session.begin():
            await api_session.execute(func.set_config("app.user_id", user_id, True))
            if tenant_id:
                is_member = await api_session.scalar(
                    text("SELECT count(*) FROM auth.memberships WHERE user_id = :user_id AND tenant_id = :tenant_id"),
                    {"user_id": user_id, "tenant_id": str(tenant_id)},
                )
                if not is_member:
                    raise PermissionDeniedException("Not a member of the tenant named in the token")
                await api_session.execute(func.set_config("app.tenant_id", str(tenant_id), True))
            yield api_session

    async def get_worker_session(request: Request[str, dict[str, Any], Any]) -> AsyncGenerator[AsyncSession]:
        claims = request.auth

        if not claims or claims.get("azp") != "placeframe-worker":
            raise PermissionDeniedException("Internal use only")

        async for session in get_session(request):
            yield session
