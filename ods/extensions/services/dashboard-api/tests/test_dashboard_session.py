"""Dashboard sign-in for access from another device (routers/dashboard_session.py)."""

from http.cookies import SimpleCookie

import dashboard_password
import pytest
import security
import session_signer
from routers import dashboard_session as ds

COOKIE = ds.SESSION_COOKIE_NAME


@pytest.fixture(autouse=True)
def _clean_state(tmp_path, monkeypatch):
    monkeypatch.setattr(dashboard_password, "PASSWORD_FILE", tmp_path / "dashboard-password.json")
    ds._FAILURES.clear()
    ds._LOGIN_LINKS.clear()
    yield
    ds._FAILURES.clear()
    ds._LOGIN_LINKS.clear()


def _set_cookies(resp):
    cookies = SimpleCookie()
    for key, value in resp.headers.raw:
        if key.lower() == b"set-cookie":
            cookies.load(value.decode("latin1"))
    return cookies


def _login(client, **payload):
    client.cookies.clear()
    return client.post("/api/auth/dashboard-session/login", json=payload)


def test_gate_rejects_missing_tampered_expired_and_foreign_cookies(test_client, monkeypatch):
    assert test_client.get("/api/auth/dashboard-session/verify").status_code == 401

    valid = ds.issue_session()
    test_client.cookies.set(COOKIE, valid)
    assert test_client.get("/api/auth/dashboard-session/verify").status_code == 204

    for value in (valid[:-2] + "xx", ds.issue_session(now=0), "v1.99999999999.abc.def", "garbage"):
        test_client.cookies.set(COOKIE, value)
        assert test_client.get("/api/auth/dashboard-session/verify").status_code == 401, value

    # An ods-session (magic link / Talk) value is never a dashboard session.
    session_signer._set_secret_for_tests("unit-test-session-secret")
    test_client.cookies.set(COOKIE, session_signer.issue(ttl_seconds=600))
    assert test_client.get("/api/auth/dashboard-session/verify").status_code == 401

    # Rotating the dashboard key signs every device out.
    test_client.cookies.set(COOKIE, valid)
    monkeypatch.setattr(security, "DASHBOARD_API_KEY", "rotated-dashboard-key")
    assert test_client.get("/api/auth/dashboard-session/verify").status_code == 401


def test_key_sign_in_sets_a_private_host_only_session(test_client):
    resp = _login(test_client, key=security.DASHBOARD_API_KEY)

    assert resp.status_code == 200, resp.text
    raw = b" ".join(v for k, v in resp.headers.raw if k.lower() == b"set-cookie").lower()
    assert b"httponly" in raw and b"samesite=strict" in raw and b"path=/" in raw
    assert b"domain=" not in raw
    assert f"max-age={ds.SESSION_TTL_SECONDS}".encode() in raw
    assert ds.session_is_valid(_set_cookies(resp)[COOKIE].value)


def test_https_terminator_sets_secure_session_cookie(test_client):
    response = test_client.post("/api/auth/dashboard-session/login",
                                json={"key": security.DASHBOARD_API_KEY},
                                headers={"X-Forwarded-Proto": "https"})
    assert response.status_code == 200
    assert _set_cookies(response)[COOKIE]["secure"] is True


@pytest.mark.parametrize("payload", [
    {"key": "not-the-dashboard-key"},
    {"token": "not-a-real-link"},
])
def test_wrong_credentials_are_rejected_without_a_session(test_client, payload):
    resp = _login(test_client, **payload)
    assert resp.status_code == 401
    assert COOKIE not in _set_cookies(resp)


@pytest.mark.parametrize("body", [None, {}, [], {"key": ""}, {"key": 5}, {"unknown": "x"},
                                  {"key": "a", "token": "b"}, {"key": "x" * 600}])
def test_malformed_sign_in_bodies_are_rejected(test_client, body):
    test_client.cookies.clear()
    resp = test_client.post("/api/auth/dashboard-session/login", json=body)
    assert resp.status_code == 422


def test_repeated_failures_are_rate_limited(test_client):
    for _ in range(ds._FAILURE_LIMIT):
        assert _login(test_client, key="wrong").status_code == 401
    assert _login(test_client, key=security.DASHBOARD_API_KEY).status_code == 429


def test_login_links_need_the_key_and_work_once(test_client):
    assert test_client.post("/api/auth/dashboard-session/link").status_code == 401

    link = test_client.post("/api/auth/dashboard-session/link", headers=test_client.auth_headers)
    assert link.status_code == 200
    body = link.json()
    assert body["fragment"] == f"#ods-login={body['token']}"
    assert body["expiresIn"] == ds.LOGIN_LINK_TTL_SECONDS

    first = _login(test_client, token=body["token"])
    assert first.status_code == 200
    assert ds.session_is_valid(_set_cookies(first)[COOKIE].value)
    assert _login(test_client, token=body["token"]).status_code == 401


def test_expired_login_links_are_rejected(test_client, monkeypatch):
    link = test_client.post("/api/auth/dashboard-session/link", headers=test_client.auth_headers).json()
    real_time = ds.time.time
    monkeypatch.setattr(ds.time, "time", lambda: real_time() + ds.LOGIN_LINK_TTL_SECONDS + 1)
    assert _login(test_client, token=link["token"]).status_code == 401


def test_status_reports_whether_a_session_cookie_is_in_use(test_client):
    test_client.cookies.clear()
    assert test_client.get("/api/auth/dashboard-session").status_code == 401
    assert test_client.get("/api/auth/dashboard-session", headers=test_client.auth_headers).json() == {
        "signedIn": True, "session": False, "passwordConfigured": False}
    test_client.cookies.set(COOKIE, ds.issue_session())
    assert test_client.get("/api/auth/dashboard-session", headers=test_client.auth_headers).json() == {
        "signedIn": True, "session": True, "passwordConfigured": False}


def test_logout_clears_the_session_cookie(test_client):
    test_client.cookies.set(COOKIE, ds.issue_session())
    resp = test_client.post("/api/auth/dashboard-session/logout")
    assert resp.status_code == 200
    raw = b" ".join(v for k, v in resp.headers.raw if k.lower() == b"set-cookie").lower()
    assert f"{COOKIE}=".encode() in raw and b"max-age=0" in raw


def test_password_setup_requires_owner_authority_and_hashes_at_rest(test_client):
    password = "my chosen long passphrase"
    assert test_client.post("/api/auth/dashboard-session/password", json={"password": password}).status_code == 401
    result = test_client.post("/api/auth/dashboard-session/password", headers=test_client.auth_headers,
                              json={"password": password})
    assert result.status_code == 200
    stored = dashboard_password.PASSWORD_FILE.read_text()
    assert password not in stored
    assert dashboard_password.verify(password)
    assert not dashboard_password.verify("wrong password")
    assert _login(test_client, password=password).status_code == 200
    assert _login(test_client, password="wrong password").status_code == 401


def test_password_recovery_revokes_old_sessions_and_outstanding_links(test_client):
    dashboard_password.save("the original passphrase")
    old = ds.issue_session()
    link = test_client.post("/api/auth/dashboard-session/link", headers=test_client.auth_headers).json()
    recovery = test_client.post("/api/auth/dashboard-session/link", headers=test_client.auth_headers).json()
    signed_in = _login(test_client, token=recovery["token"])
    assert signed_in.status_code == 200 and signed_in.json()["passwordSetup"] is True
    result = test_client.post("/api/auth/dashboard-session/password", headers=test_client.auth_headers,
                              json={"password": "my replacement passphrase"})
    assert result.status_code == 200
    assert not ds.session_is_valid(old)
    assert ds.session_is_valid(_set_cookies(result)[COOKIE].value)
    assert _login(test_client, token=link["token"]).status_code == 401
    assert _login(test_client, password="the original passphrase").status_code == 401
    assert _login(test_client, password="my replacement passphrase").status_code == 200


@pytest.mark.parametrize("password", ["a", "short", "x" * 11, "x" * 128])
def test_owner_can_choose_any_nonempty_password(test_client, password):
    result = test_client.post("/api/auth/dashboard-session/password", headers=test_client.auth_headers,
                              json={"password": password})
    assert result.status_code == 200
    assert _login(test_client, password=password).status_code == 200


@pytest.mark.parametrize("password", [None, 123, "", "x" * 129])
def test_password_policy_preserves_existing_credential(test_client, password):
    dashboard_password.save("existing long passphrase")
    before = dashboard_password.PASSWORD_FILE.read_bytes()
    result = test_client.post("/api/auth/dashboard-session/password", headers=test_client.auth_headers,
                              json={"password": password})
    assert result.status_code == 422
    assert dashboard_password.PASSWORD_FILE.read_bytes() == before


def test_damaged_password_storage_fails_closed(test_client):
    dashboard_password.PASSWORD_FILE.write_text("not json")
    assert _login(test_client, password="any password").status_code == 503
    assert test_client.get("/api/auth/dashboard-session", headers=test_client.auth_headers).status_code == 503


def test_password_persists_across_module_reload():
    import importlib
    path = dashboard_password.PASSWORD_FILE
    dashboard_password.save("retained after restart")
    revision = dashboard_password.revision()
    try:
        importlib.reload(dashboard_password)
        dashboard_password.PASSWORD_FILE = path
        assert dashboard_password.verify("retained after restart")
        assert dashboard_password.revision() == revision
    finally:
        dashboard_password.PASSWORD_FILE = path


def test_failed_password_write_preserves_access(test_client, monkeypatch):
    dashboard_password.save("existing long passphrase")
    before = dashboard_password.PASSWORD_FILE.read_bytes()
    previous_session = ds.issue_session()
    def failed_replace(*args):
        raise OSError("fixture: storage full")
    monkeypatch.setattr(dashboard_password.os, "replace", failed_replace)
    result = test_client.post("/api/auth/dashboard-session/password", headers=test_client.auth_headers,
                              json={"password": "my replacement passphrase"})
    assert result.status_code == 503
    assert dashboard_password.PASSWORD_FILE.read_bytes() == before
    assert dashboard_password.verify("existing long passphrase")
    assert ds.session_is_valid(previous_session)
    assert list(dashboard_password.PASSWORD_FILE.parent.glob(".dashboard-password-*")) == []


def test_password_file_is_private_on_posix():
    import os
    import stat
    dashboard_password.save("my chosen long passphrase")
    if os.name == "posix":
        assert stat.S_IMODE(dashboard_password.PASSWORD_FILE.stat().st_mode) == 0o600


# --- Link purposes: recovery (default) and pair (phone remote) ---------------

def _link(client, body=None):
    if body is None:
        return client.post("/api/auth/dashboard-session/link", headers=client.auth_headers)
    return client.post("/api/auth/dashboard-session/link", headers=client.auth_headers, json=body)


@pytest.mark.parametrize("body", [None, {}, {"purpose": "recovery"}])
def test_links_default_to_recovery_and_ask_for_a_password(test_client, body):
    dashboard_password.save("the original passphrase")
    link = _link(test_client, body)
    assert link.status_code == 200 and link.json()["purpose"] == "recovery"
    signed_in = _login(test_client, token=link.json()["token"])
    assert signed_in.status_code == 200 and signed_in.json()["passwordSetup"] is True


@pytest.mark.parametrize("configured", [True, False])
def test_pair_links_sign_in_without_password_setup(test_client, configured):
    if configured:
        dashboard_password.save("the original passphrase")
    link = _link(test_client, {"purpose": "pair"})
    assert link.status_code == 200
    body = link.json()
    assert body["purpose"] == "pair" and body["expiresIn"] == ds.LOGIN_LINK_TTL_SECONDS
    assert link.headers["cache-control"] == "no-store"
    signed_in = _login(test_client, token=body["token"])
    assert signed_in.status_code == 200
    assert signed_in.json() == {"signedIn": True, "passwordSetup": False}
    assert ds.session_is_valid(_set_cookies(signed_in)[COOKIE].value)


def test_pair_links_work_once_and_expire(test_client, monkeypatch):
    first = _link(test_client, {"purpose": "pair"}).json()["token"]
    assert _login(test_client, token=first).status_code == 200
    assert _login(test_client, token=first).status_code == 401

    second = _link(test_client, {"purpose": "pair"}).json()["token"]
    real_time = ds.time.time
    monkeypatch.setattr(ds.time, "time", lambda: real_time() + ds.LOGIN_LINK_TTL_SECONDS + 1)
    assert _login(test_client, token=second).status_code == 401


@pytest.mark.parametrize("body", [{"purpose": "owner"}, {"purpose": 1}, {"purpose": "pair", "x": 1}, ["pair"], "pair"])
def test_unknown_link_purposes_are_rejected(test_client, body):
    assert _link(test_client, body).status_code == 422
    assert ds._LOGIN_LINKS == {}


def test_pair_links_need_the_key(test_client):
    assert test_client.post("/api/auth/dashboard-session/link", json={"purpose": "pair"}).status_code == 401
    assert ds._LOGIN_LINKS == {}


def test_link_tokens_are_never_logged(test_client, caplog):
    caplog.set_level("DEBUG")
    token = _link(test_client, {"purpose": "pair"}).json()["token"]
    _login(test_client, token=token)
    _login(test_client, token=token)
    assert token not in caplog.text


# --- Sign out all phones ------------------------------------------------------

def _revoke_all(client, **kwargs):
    return client.post("/api/auth/dashboard-session/revoke-all", **kwargs)


def test_revoke_all_requires_the_key(test_client):
    old = ds.issue_session()
    test_client.cookies.set(COOKIE, old)
    assert _revoke_all(test_client).status_code == 401
    assert ds.session_is_valid(old)


def test_revoke_all_signs_out_old_sessions_and_links_but_not_sign_in(test_client):
    dashboard_password.save("the original passphrase")
    old = ds.issue_session()
    pair = _link(test_client, {"purpose": "pair"}).json()["token"]
    test_client.cookies.clear()
    result = _revoke_all(test_client, headers=test_client.auth_headers)
    assert result.status_code == 200 and result.json() == {"revoked": True, "session": False}
    assert COOKIE not in _set_cookies(result)
    assert not ds.session_is_valid(old)
    assert _login(test_client, token=pair).status_code == 401
    # Sign-in keeps working, with the same password and with new links.
    assert _login(test_client, password="the original passphrase").status_code == 200
    fresh = _link(test_client, {"purpose": "pair"}).json()["token"]
    signed_in = _login(test_client, token=fresh)
    assert signed_in.status_code == 200
    assert ds.session_is_valid(_set_cookies(signed_in)[COOKIE].value)


def test_revoke_all_keeps_the_calling_browser_signed_in(test_client):
    caller = ds.issue_session()
    other = ds.issue_session()
    test_client.cookies.set(COOKIE, caller)
    result = _revoke_all(test_client, headers=test_client.auth_headers)
    assert result.status_code == 200 and result.json()["session"] is True
    renewed = _set_cookies(result)[COOKIE].value
    assert renewed != caller and ds.session_is_valid(renewed)
    assert not ds.session_is_valid(caller) and not ds.session_is_valid(other)


def test_revoke_all_persists_privately_and_survives_reload():
    import importlib
    import os
    import stat
    before = ds.issue_session()
    dashboard_password.bump_session_revision()
    path = dashboard_password.PASSWORD_FILE
    revision = dashboard_password.session_revision()
    record = path.with_name("dashboard-session-revision.json")
    assert len(revision) == 48 and record.is_file()
    if os.name == "posix":
        assert stat.S_IMODE(record.stat().st_mode) == 0o600
    try:
        importlib.reload(dashboard_password)
        dashboard_password.PASSWORD_FILE = path
        assert dashboard_password.session_revision() == revision
        assert not ds.session_is_valid(before)
    finally:
        dashboard_password.PASSWORD_FILE = path


def test_sessions_from_before_the_revision_existed_stay_valid():
    # Upgrading must not sign anyone out until the owner asks for it.
    assert dashboard_password.session_revision() == ""
    assert ds.session_is_valid(ds.issue_session())


def test_password_change_still_revokes_after_revoke_all(test_client):
    dashboard_password.bump_session_revision()
    old = ds.issue_session()
    link = _link(test_client).json()["token"]
    result = test_client.post("/api/auth/dashboard-session/password", headers=test_client.auth_headers,
                              json={"password": "my replacement passphrase"})
    assert result.status_code == 200
    assert not ds.session_is_valid(old)
    assert _login(test_client, token=link).status_code == 401
    assert ds.session_is_valid(_set_cookies(result)[COOKIE].value)


def test_damaged_session_revision_fails_closed(test_client):
    dashboard_password.PASSWORD_FILE.with_name("dashboard-session-revision.json").write_text("{}")
    test_client.cookies.set(COOKIE, "v1.99999999999.abc.def")
    assert test_client.get("/api/auth/dashboard-session/verify").status_code == 503
    # Sign out all phones replaces the damaged record and restores sign-in.
    assert _revoke_all(test_client, headers=test_client.auth_headers).status_code == 200
    assert ds.session_is_valid(ds.issue_session())


def test_failed_revoke_all_write_preserves_sessions(test_client, monkeypatch):
    old = ds.issue_session()
    def failed_replace(*args):
        raise OSError("fixture: storage full")
    monkeypatch.setattr(dashboard_password.os, "replace", failed_replace)
    assert _revoke_all(test_client, headers=test_client.auth_headers).status_code == 503
    assert ds.session_is_valid(old)
    assert list(dashboard_password.PASSWORD_FILE.parent.glob(".dashboard-session-revision-*")) == []
