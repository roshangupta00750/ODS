"""Phone remote: network access status and QR pair links (routers/remote_access.py)."""

from http.cookies import SimpleCookie
from urllib.parse import urlsplit

import dashboard_password
import pytest
from routers import dashboard_session as ds
from routers import remote_access


@pytest.fixture(autouse=True)
def _clean_state(tmp_path, monkeypatch):
    monkeypatch.setattr(dashboard_password, "PASSWORD_FILE", tmp_path / "dashboard-password.json")
    ds._FAILURES.clear()
    ds._LOGIN_LINKS.clear()
    yield
    ds._FAILURES.clear()
    ds._LOGIN_LINKS.clear()


@pytest.fixture
def env(monkeypatch):
    values = {}
    monkeypatch.setattr(remote_access, "read_live_env_values",
                        lambda keys: {key: values.get(key, "") for key in keys})
    return values


def _token(url):
    fragment = urlsplit(url).fragment
    assert fragment.startswith("ods-login=")
    return fragment.removeprefix("ods-login=")


@pytest.mark.parametrize("path,method", [("/api/remote/status", "get"), ("/api/remote/pair", "post")])
def test_remote_endpoints_require_the_key(test_client, env, path, method):
    env.update({"BIND_ADDRESS": "0.0.0.0", "ODS_REMOTE_HOST": "192.168.1.20"})
    assert getattr(test_client, method)(path).status_code == 401
    assert ds._LOGIN_LINKS == {}


@pytest.mark.parametrize("bind", ["", "127.0.0.1", "127.0.1.1", "localhost", "::1"])
def test_status_reports_off_for_loopback_binds(test_client, env, bind):
    env.update({"BIND_ADDRESS": bind, "ODS_REMOTE_HOST": "192.168.1.20"})
    body = test_client.get("/api/remote/status", headers=test_client.auth_headers).json()
    assert body["enabled"] is False
    assert body["url"] is None and body["host"] is None
    assert body["port"] == 3011
    assert body["enableCommand"] == "ods remote on"


def test_pair_is_refused_while_network_access_is_off(test_client, env):
    env.update({"BIND_ADDRESS": "127.0.0.1", "ODS_REMOTE_HOST": "192.168.1.20"})
    response = test_client.post("/api/remote/pair", headers=test_client.auth_headers)
    assert response.status_code == 409
    assert "ods remote on" in response.json()["detail"]
    assert ds._LOGIN_LINKS == {}


def test_status_uses_the_address_recorded_by_the_cli(test_client, env):
    env.update({"BIND_ADDRESS": "0.0.0.0", "DASHBOARD_REMOTE_PORT": "3111", "ODS_REMOTE_HOST": "192.168.1.20"})
    body = test_client.get("/api/remote/status", headers=test_client.auth_headers).json()
    assert body["enabled"] is True
    assert body["url"] == "http://192.168.1.20:3111/"
    assert body["hostSource"] == "configured"


def test_a_specific_bind_address_is_the_lan_address(test_client, env):
    env.update({"BIND_ADDRESS": "10.0.0.5"})
    body = test_client.get("/api/remote/status", headers=test_client.auth_headers).json()
    assert body["url"] == "http://10.0.0.5:3011/" and body["hostSource"] == "bind-address"


def test_request_host_is_used_only_for_private_lan_addresses(test_client, env):
    env.update({"BIND_ADDRESS": "0.0.0.0"})
    lan = test_client.get("/api/remote/status", headers={**test_client.auth_headers, "Host": "192.168.1.30:3011"})
    assert lan.json()["url"] == "http://192.168.1.30:3011/" and lan.json()["hostSource"] == "request"
    for host in ("localhost:3001", "127.0.0.1:3001", "evil.example.com", "8.8.8.8:3011", "169.254.1.1"):
        body = test_client.get("/api/remote/status", headers={**test_client.auth_headers, "Host": host}).json()
        assert body["url"] is None, host


@pytest.mark.parametrize("value", ["127.0.0.1", "0.0.0.0", "localhost", "bad host", "a/b", "http://x", "999.1.1.1"])
def test_unusable_recorded_hosts_are_ignored(test_client, env, value):
    env.update({"BIND_ADDRESS": "0.0.0.0", "ODS_REMOTE_HOST": value})
    body = test_client.get("/api/remote/status", headers=test_client.auth_headers).json()
    assert body["url"] is None


def test_pair_without_a_known_address_mints_nothing(test_client, env):
    env.update({"BIND_ADDRESS": "0.0.0.0"})
    response = test_client.post("/api/remote/pair", headers=test_client.auth_headers)
    assert response.status_code == 409 and "ods remote pair" in response.json()["detail"]
    assert ds._LOGIN_LINKS == {}


def test_pair_returns_a_one_time_url_and_svg_qr(test_client, env):
    env.update({"BIND_ADDRESS": "0.0.0.0", "ODS_REMOTE_HOST": "ods-box.local"})
    response = test_client.post("/api/remote/pair", headers=test_client.auth_headers)
    assert response.status_code == 200
    assert response.headers["cache-control"] == "no-store"
    body = response.json()
    assert body["expiresIn"] == ds.LOGIN_LINK_TTL_SECONDS
    parts = urlsplit(body["url"])
    assert (parts.scheme, parts.netloc, parts.path, parts.query) == ("http", "ods-box.local:3011", "/remote", "")
    assert body["qrSvg"].lstrip().startswith("<") and "<svg" in body["qrSvg"]

    # The token is a pair link: it signs a phone in once, without password setup.
    token = _token(body["url"])
    test_client.cookies.clear()
    signed_in = test_client.post("/api/auth/dashboard-session/login", json={"token": token})
    assert signed_in.status_code == 200 and signed_in.json()["passwordSetup"] is False
    cookies = SimpleCookie()
    for key, value in signed_in.headers.raw:
        if key.lower() == b"set-cookie":
            cookies.load(value.decode("latin1"))
    assert ds.session_is_valid(cookies[ds.SESSION_COOKIE_NAME].value)
    test_client.cookies.clear()
    assert test_client.post("/api/auth/dashboard-session/login", json={"token": token}).status_code == 401


def test_pair_links_are_revoked_by_sign_out_all(test_client, env):
    env.update({"BIND_ADDRESS": "0.0.0.0", "ODS_REMOTE_HOST": "192.168.1.20"})
    url = test_client.post("/api/remote/pair", headers=test_client.auth_headers).json()["url"]
    assert test_client.post("/api/auth/dashboard-session/revoke-all", headers=test_client.auth_headers).status_code == 200
    test_client.cookies.clear()
    assert test_client.post("/api/auth/dashboard-session/login", json={"token": _token(url)}).status_code == 401


def test_pair_still_answers_without_the_qrcode_library(test_client, env, monkeypatch):
    env.update({"BIND_ADDRESS": "0.0.0.0", "ODS_REMOTE_HOST": "192.168.1.20"})
    monkeypatch.setattr(remote_access, "_qr_svg", lambda text: None)
    body = test_client.post("/api/remote/pair", headers=test_client.auth_headers).json()
    assert body["qrSvg"] is None and body["url"].startswith("http://192.168.1.20:3011/remote#ods-login=")


def test_pair_tokens_are_never_logged(test_client, env, caplog):
    caplog.set_level("DEBUG")
    env.update({"BIND_ADDRESS": "0.0.0.0", "ODS_REMOTE_HOST": "192.168.1.20"})
    url = test_client.post("/api/remote/pair", headers=test_client.auth_headers).json()["url"]
    assert _token(url) not in caplog.text
