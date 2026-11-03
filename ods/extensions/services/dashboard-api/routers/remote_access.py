"""Phone remote: pair a phone on the same network with a QR code.

Network access is ODS's existing LAN mode: ``BIND_ADDRESS`` other than
loopback publishes the dashboard's sign-in-required listener
(``DASHBOARD_REMOTE_PORT``, default 3011). ``ods remote on|off`` edits it and
recreates the dashboard; this router only reads the state and mints pair
links, both behind ``verify_api_key`` (nginx's admin gate).

How the API learns the machine's LAN address. The container cannot see the
host's interfaces (Docker bridge, or the Colima VM on macOS), so, in order:

1. ``ODS_REMOTE_HOST`` from the live ``.env``. ``ods remote on`` and
   ``ods remote pair`` record the address the CLI detected on the host; an
   owner may set a hostname instead (e.g. ``ods-box.local``).
2. A specific ``BIND_ADDRESS`` (not 0.0.0.0), which is the LAN address.
3. The Host header of this request, only when it names a private IPv4
   address or a ``.local`` name, i.e. the owner already reached the dashboard
   over the LAN. A forged Host only changes the URL shown to that caller.

The pair URL carries a one-time token in the fragment (``#ods-login=``), so
it never reaches nginx or API logs. Tokens are never logged here.
"""

from __future__ import annotations

import ipaddress
import logging
import re

from config import read_live_env_values
from fastapi import APIRouter, Depends, HTTPException, Request, Response
from routers import dashboard_session
from security import verify_api_key

logger = logging.getLogger(__name__)

router = APIRouter(tags=["remote-access"])

DEFAULT_REMOTE_PORT = 3011
ENABLE_COMMAND = "ods remote on"
# Phones land on the compact remote view rather than the full workspace.
REMOTE_PATH = "/remote"
_HOSTNAME_RE = re.compile(r"^(?=.{1,253}$)[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$")
_LOOPBACK_NAMES = {"", "localhost", "::1", "[::1]"}
_WILDCARD_BINDS = {"0.0.0.0", "::", "[::]"}


def _ipv4(value: str) -> ipaddress.IPv4Address | None:
    try:
        address = ipaddress.ip_address(value)
    except ValueError:
        return None
    return address if isinstance(address, ipaddress.IPv4Address) else None


def _is_loopback(value: str) -> bool:
    address = _ipv4(value)
    return value.lower() in _LOOPBACK_NAMES or bool(address and address.is_loopback)


def network_access_enabled(bind_address: str) -> bool:
    return not _is_loopback((bind_address or "127.0.0.1").strip())


def _usable_host(value: str) -> str | None:
    """An IPv4 literal or DNS name that a phone can open, never loopback."""
    value = (value or "").strip()
    if not value or _is_loopback(value) or value in _WILDCARD_BINDS:
        return None
    address = _ipv4(value)
    if address is not None:
        return None if address.is_unspecified or address.is_multicast else str(address)
    return value.lower() if _HOSTNAME_RE.match(value) and not value.replace(".", "").isdigit() else None


def _request_lan_host(request: Request) -> str | None:
    hostname = (request.url.hostname or "").strip().lower()
    address = _ipv4(hostname)
    if address is not None:
        return str(address) if address.is_private and not address.is_loopback and not address.is_link_local else None
    if hostname.endswith(".local"):
        return _usable_host(hostname)
    return None


def _remote_port(raw: str) -> int:
    raw = (raw or "").strip()
    if raw.isdigit() and 0 < int(raw) < 65536:
        return int(raw)
    return DEFAULT_REMOTE_PORT


def remote_state(request: Request) -> dict:
    values = read_live_env_values(("BIND_ADDRESS", "DASHBOARD_REMOTE_PORT", "ODS_REMOTE_HOST"))
    bind = (values.get("BIND_ADDRESS") or "127.0.0.1").strip()
    port = _remote_port(values.get("DASHBOARD_REMOTE_PORT", ""))
    enabled = network_access_enabled(bind)
    host, source = None, None
    if enabled:
        for candidate, origin in (
            (_usable_host(values.get("ODS_REMOTE_HOST", "")), "configured"),
            (_usable_host(bind), "bind-address"),
            (_request_lan_host(request), "request"),
        ):
            if candidate:
                host, source = candidate, origin
                break
    return {
        "enabled": enabled,
        "bindAddress": bind,
        "port": port,
        "host": host,
        "hostSource": source,
        "url": f"http://{host}:{port}/" if host else None,
        "enableCommand": ENABLE_COMMAND,
        "linkTtlSeconds": dashboard_session.LOGIN_LINK_TTL_SECONDS,
    }


def _qr_svg(text: str) -> str | None:
    """An SVG QR code (no PIL needed), or None without the qrcode library."""
    try:
        import qrcode  # noqa: PLC0415
        import qrcode.image.svg  # noqa: PLC0415
    except ImportError:
        return None
    image = qrcode.make(text, image_factory=qrcode.image.svg.SvgPathImage, box_size=10, border=2)
    rendered = image.to_string(encoding="unicode")
    return rendered if isinstance(rendered, str) else rendered.decode("utf-8")


@router.get("/api/remote/status", dependencies=[Depends(verify_api_key)])
def remote_status(request: Request, response: Response) -> dict:
    """Whether network access (LAN mode) is on and the address phones use."""
    response.headers["Cache-Control"] = "no-store"
    return remote_state(request)


@router.post("/api/remote/pair", dependencies=[Depends(verify_api_key)])
def remote_pair(request: Request, response: Response) -> dict:
    """Mint a one-time pair link (10 minutes) and its QR code.

    Scanning it signs that phone in without choosing a password. Refused
    while network access is off or the LAN address is unknown, so no token
    is minted that nobody could use."""
    state = remote_state(request)
    if not state["enabled"]:
        raise HTTPException(status_code=409, detail=f"Network access is off. Run `{ENABLE_COMMAND}` on the ODS machine.")
    if not state["host"]:
        raise HTTPException(
            status_code=409,
            detail="ODS does not know this machine's network address yet. Run `ods remote pair` on the ODS machine, "
                   "or set ODS_REMOTE_HOST in .env.",
        )
    token = dashboard_session.mint_login_link("pair")
    url = f"http://{state['host']}:{state['port']}{REMOTE_PATH}#ods-login={token}"
    response.headers["Cache-Control"] = "no-store"
    logger.info("phone pair link issued host_source=%s", state["hostSource"])
    return {
        "url": url,
        "expiresIn": dashboard_session.LOGIN_LINK_TTL_SECONDS,
        "qrSvg": _qr_svg(url),
        "host": state["host"],
        "port": state["port"],
    }
