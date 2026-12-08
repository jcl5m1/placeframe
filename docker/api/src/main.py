from functools import partial
from os import environ

from common.litestar import create_litestar_app
from litestar.middleware.base import DefineMiddleware
from litestar.openapi.config import OpenAPIConfig
from litestar.openapi.plugins import ScalarRenderPlugin
from litestar.openapi.spec import Components, OAuthFlow, OAuthFlows, SecurityScheme, Server

from .auth import AuthMiddleware
from .geofence import GeofenceMiddleware
from .routers.account_age import router as account_age_router
from .routers.camera_profiles import router as camera_profiles_router
from .routers.capture_sessions import router as capture_sessions_router
from .routers.consents import router as consents_router
from .routers.devices import pair_help
from .routers.devices import router as devices_router
from .routers.graph import router as graph_router
from .routers.groups import router as groups_router
from .routers.layers import router as layers_router
from .routers.leases import router as leases_router
from .routers.localization import router as localization_router
from .routers.localization_evaluations import router as localization_evaluations_router
from .routers.localization_maps import router as localization_maps_router
from .routers.map_groups import router as map_groups_router
from .routers.nodes import router as nodes_router
from .routers.reconstructions import router as reconstructions_router
from .routers.zed_box_logs import router as zed_box_logs_router
from .settings import get_settings

#####
if environ.get("CODEGEN"):
    middleware: list[partial[AuthMiddleware] | DefineMiddleware] = []

    openapi_config = OpenAPIConfig("Placeframe", "0.1.0", servers=[Server(url="http://localhost:8000")])

else:
    settings = get_settings()

    # Open: the pairing help page of the QR code, the redeem of a pairing code and the device token endpoint (they
    # make the token; device_auth.py and routers/devices.py limit them).
    middleware = [
        # The geo-fence first (outermost): a request from a blocked country or region gets 451 before the token check.
        DefineMiddleware(GeofenceMiddleware),
        partial(
            AuthMiddleware,
            exclude=[
                r"^/$",
                r"^/health/?$",
                r"^/schema(?:/.*)?$",
                # The dev site (#682) is for admins only: no open pairing paths (they write device rows).
                *([] if settings.is_dev_site() else [r"^/pair/[^/]+/?$", r"^/devices/pair/?$", r"^/devices/token/?$"]),
            ],
        ),
    ]

    openapi_config = OpenAPIConfig(
        "Placeframe",
        "0.1.0",
        servers=[Server(url=str(settings.public_url))],
        security=[{"oauth2": ["openid"]}, {"bearerAuth": []}],
        render_plugins=[
            ScalarRenderPlugin(
                options={
                    "authentication": {
                        "preferredSecurityScheme": "oauth2",
                        "securitySchemes": {
                            "oauth2": {
                                "flows": {
                                    "authorizationCode": {
                                        "x-scalar-client-id": settings.auth_audience,
                                        "x-usePkce": "SHA-256",
                                        "selectedScopes": ["openid", "email", "profile"],
                                    }
                                }
                            }
                        },
                    }
                }
            )
        ],
        components=Components(
            security_schemes={
                "oauth2": SecurityScheme(
                    type="oauth2",
                    flows=OAuthFlows(
                        authorization_code=OAuthFlow(
                            authorization_url=str(settings.auth_url),
                            token_url=str(settings.auth_token_url),
                            scopes={"openid": "OpenID scope", "email": "Email", "profile": "Profile"},
                        )
                    ),
                ),
                "bearerAuth": SecurityScheme(
                    type="http",
                    scheme="bearer",
                    bearer_format="JWT",
                    description="Paste a raw access token (e.g., from Keycloak).",
                ),
            }
        ),
    )


app = create_litestar_app(
    [
        capture_sessions_router,
        leases_router,
        reconstructions_router,
        localization_maps_router,
        map_groups_router,
        localization_evaluations_router,
        localization_router,
        camera_profiles_router,
        devices_router,
        consents_router,
        pair_help,
        groups_router,
        layers_router,
        nodes_router,
        graph_router,
        zed_box_logs_router,
        account_age_router,
    ],
    openapi_config,
    middleware,
    # Local patch: 4 GiB. Merged map captures (POST /capture_sessions) grow with each recording and passed
    # the 1 GiB default (1.11 GB, task #165). The tar part is spooled to disk and streamed to MinIO, not held in RAM.
    request_max_body_size=4 * 1024 * 1024 * 1024,
)
