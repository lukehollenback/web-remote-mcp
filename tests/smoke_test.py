#!/usr/bin/env python3
"""End-to-end test of sign-in and tools on a running web-remote-mcp container.

Runs the same OAuth flow Claude uses (dynamic client registration, PKCE, password
sign-in, approval, token exchange, refresh), checks that the gate turns away everything
else, and calls sharp-search's tools. It makes no request to an outside website.

Usage: smoke_test.py BASE_URL PASSWORD GRACE_SECONDS TOKEN_FILE
  GRACE_SECONDS  the server's REFRESH_TOKEN_GRACE_PERIOD
  TOKEN_FILE     where to write a working access token, for tests that run later
Standard library only. Ids in brackets are criteria in docs/specs/web-remote-mcp.md.
"""

import base64
import hashlib
import http.cookiejar
import json
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = sys.argv[1].rstrip("/")
PASSWORD = sys.argv[2]
GRACE_SECONDS = int(sys.argv[3])
TOKEN_FILE = sys.argv[4]
REDIRECT_URI = "https://claude.ai/api/mcp/auth_callback"

failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)
    return cond


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(
    urllib.request.HTTPCookieProcessor(jar), NoRedirect()
)


def request(method, path, body=None, headers=None, form=False):
    url = path if path.startswith("http") else BASE + path
    data = None
    headers = dict(headers or {})
    if body is not None:
        if form:
            data = urllib.parse.urlencode(body).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        resp = opener.open(req, timeout=30)
    except urllib.error.HTTPError as e:
        resp = e
    # resp.headers is case-insensitive (Go sends "Www-Authenticate")
    return resp.status, resp.headers, resp.read().decode("utf-8", "replace")


def location(headers):
    loc = headers.get("Location") or ""
    return urllib.parse.urljoin(BASE + "/", loc)


def mcp_payload(text):
    """Return the JSON-RPC message from a JSON or SSE response body."""
    text = text.strip()
    if text.startswith("{"):
        return json.loads(text)
    for line in text.splitlines():
        if line.startswith("data:"):
            return json.loads(line[5:].strip())
    raise ValueError("no JSON-RPC message in response: " + text[:200])


def call_tool(headers, name, arguments):
    """Return the text and the isError flag of a tool call."""
    _, _, text = request("POST", "/mcp", {
        "jsonrpc": "2.0", "id": 3, "method": "tools/call",
        "params": {"name": name, "arguments": arguments},
    }, headers)
    result = mcp_payload(text)["result"]
    return result["content"][0]["text"], result.get("isError", False)


MCP_HEADERS = {"Accept": "application/json, text/event-stream"}
INIT = {
    "jsonrpc": "2.0",
    "id": 1,
    "method": "initialize",
    "params": {
        "protocolVersion": "2025-06-18",
        "capabilities": {},
        "clientInfo": {"name": "smoke-test", "version": "1"},
    },
}

# --- Discovery ---------------------------------------------------------------
status, _, body = request("GET", "/.well-known/oauth-authorization-server")
check(status == 200, "[AC-S1] authorization server metadata is served")
meta = json.loads(body) if status == 200 else {}
check(meta.get("issuer", "").rstrip("/") == BASE, "[AC-S1] issuer matches EXTERNAL_URL")
check("S256" in meta.get("code_challenge_methods_supported", []), "[AC-S1] PKCE S256 advertised")
check("plain" not in meta.get("code_challenge_methods_supported", []), "[AC-S1] PKCE plain not advertised")

status, _, _ = request("GET", "/.well-known/oauth-protected-resource")
check(status == 200, "protected resource metadata is served")

# --- The gate turns away unauthenticated requests --------------------------------
status, headers, _ = request("POST", "/mcp", INIT, MCP_HEADERS)
check(status == 401, "[AC-S2] /mcp without a token returns 401")
check("resource_metadata" in headers.get("WWW-Authenticate", ""), "[AC-S2] 401 carries WWW-Authenticate with resource metadata")

status, _, _ = request("POST", "/mcp", INIT, {**MCP_HEADERS, "Authorization": "Bearer not-a-token"})
check(status == 401, "[AC-S2] /mcp with a garbage token returns 401")

status, _, _ = request("GET", "/", None)
check(status in (401, 404), "/ is not served without a token")

# --- Dynamic client registration ---------------------------------------------
status, _, _ = request("POST", "/.idp/register", {
    "redirect_uris": ["http://evil.example/cb"],
    "token_endpoint_auth_method": "none",
})
check(status == 400, "[AC-S5] registration rejects a non-HTTPS, non-loopback redirect URI")

status, _, body = request("POST", "/.idp/register", {
    "client_name": "smoke-test",
    "redirect_uris": [REDIRECT_URI],
    "token_endpoint_auth_method": "none",
    "grant_types": ["authorization_code", "refresh_token"],
    "response_types": ["code"],
})
check(status in (200, 201), "registration accepts a claude.ai-style client")
client_id = json.loads(body).get("client_id", "") if status in (200, 201) else ""
check(bool(client_id), "registration returns a client_id")

# --- Authorization with PKCE, wrong then right password ----------------------------
verifier = secrets.token_urlsafe(48)
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
state = secrets.token_urlsafe(16)
q = urllib.parse.urlencode({
    "response_type": "code",
    "client_id": client_id,
    "redirect_uri": REDIRECT_URI,
    "code_challenge": challenge,
    "code_challenge_method": "S256",
    "state": state,
})
status, headers, _ = request("GET", "/.idp/auth?" + q)
consent_url = location(headers)
check(status == 302 and consent_url.startswith(BASE + "/.idp/auth/"), "authorization request is accepted")

status, headers, _ = request("GET", consent_url)
login_url = location(headers)
check(status == 302 and "/.auth/login" in login_url, "approval page requires sign-in first")
rd = urllib.parse.parse_qs(urllib.parse.urlparse(login_url).query).get("rd", [""])[0]

status, _, body = request("POST", "/.auth/login", {"password": "wrong-password", "rd": rd}, form=True)
check(status == 400 and "Invalid password" in body, "[AC-S3] wrong password is rejected")

status, _, body = request("GET", consent_url)
check(status == 302, "[AC-S3] approval page is still locked after a wrong password")

status, headers, _ = request("POST", "/.auth/login", {"password": PASSWORD, "rd": rd}, form=True)
check(status == 302 and location(headers) == BASE + rd, "[AC-S4] right password signs in and returns to the approval page")

status, _, body = request("GET", consent_url)
check(status == 200 and REDIRECT_URI in body, "approval page shows the redirect address")

status, headers, _ = request("POST", consent_url, {}, form=True)
cb = location(headers)
check(status in (302, 303) and cb.startswith(REDIRECT_URI), "approval redirects to the client")
cb_q = urllib.parse.parse_qs(urllib.parse.urlparse(cb).query)
code = cb_q.get("code", [""])[0]
check(bool(code), "approval returns an authorization code")
check(cb_q.get("state", [""])[0] == state, "state is echoed back")

# --- Authorization without PKCE never yields a code ----------------------------------
# The proxy checks PKCE when the approval is submitted, so walk all the way through.
q = urllib.parse.urlencode({
    "response_type": "code",
    "client_id": client_id,
    "redirect_uri": REDIRECT_URI,
    "state": secrets.token_urlsafe(16),
})
_, headers, _ = request("GET", "/.idp/auth?" + q)
nopkce_url = location(headers)
if nopkce_url.startswith(BASE + "/.idp/auth/"):
    _, headers, _ = request("POST", nopkce_url, {}, form=True)
    nopkce_url = location(headers)
nopkce_q = urllib.parse.parse_qs(urllib.parse.urlparse(nopkce_url).query)
check("code" not in nopkce_q and "error" in nopkce_q, "[AC-S5] authorization without PKCE ends in an error, never a code")

# --- Token exchange --------------------------------------------------------------
status, _, body = request("POST", "/.idp/token", {
    "grant_type": "authorization_code",
    "code": code,
    "redirect_uri": REDIRECT_URI,
    "client_id": client_id,
    "code_verifier": "wrong-" + verifier,
}, form=True)
check(status == 400, "[AC-S5] token exchange with the wrong PKCE verifier is refused")

# A failed exchange may burn the code, so run a second authorization for the real one.
verifier = secrets.token_urlsafe(48)
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
state = secrets.token_urlsafe(16)
q = urllib.parse.urlencode({
    "response_type": "code", "client_id": client_id, "redirect_uri": REDIRECT_URI,
    "code_challenge": challenge, "code_challenge_method": "S256", "state": state,
})
_, headers, _ = request("GET", "/.idp/auth?" + q)
consent_url = location(headers)
_, headers, _ = request("POST", consent_url, {}, form=True)
code = urllib.parse.parse_qs(urllib.parse.urlparse(location(headers)).query).get("code", [""])[0]

status, _, body = request("POST", "/.idp/token", {
    "grant_type": "authorization_code",
    "code": code,
    "redirect_uri": REDIRECT_URI,
    "client_id": client_id,
    "code_verifier": verifier,
}, form=True)
check(status == 200, "[AC-S4] token exchange succeeds")
tokens = json.loads(body) if status == 200 else {}
access = tokens.get("access_token", "")
refresh = tokens.get("refresh_token", "")
check(bool(access) and bool(refresh), "[AC-S4] access and refresh tokens are issued")

# --- MCP through the gate ----------------------------------------------------------
tampered = access[:-4] + ("AAAA" if not access.endswith("AAAA") else "BBBB")
status, _, _ = request("POST", "/mcp", INIT, {**MCP_HEADERS, "Authorization": "Bearer " + tampered})
check(status == 401, "[AC-S2] a tampered token is refused")

auth = {**MCP_HEADERS, "Authorization": "Bearer " + access}
status, headers, body = request("POST", "/mcp", INIT, auth)
check(status == 200, "[AC-S4] MCP initialize succeeds with a valid token")
session_id = headers.get("Mcp-Session-Id")
if session_id:
    auth["Mcp-Session-Id"] = session_id
try:
    init = mcp_payload(body)
    check("result" in init, "initialize returns a result")
except Exception as e:  # noqa: BLE001
    check(False, f"initialize response parses ({e})")

request("POST", "/mcp", {"jsonrpc": "2.0", "method": "notifications/initialized"}, auth)

status, _, body = request("POST", "/mcp", {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, auth)
tools = {t["name"]: t for t in mcp_payload(body)["result"]["tools"]}
check(sorted(tools) == ["fetch", "search"], "[AC-T1] the tools are exactly search and fetch")
check(all(t.get("annotations", {}).get("readOnlyHint") is True for t in tools.values()),
      "[AC-T1] both tools are marked read-only")

for address in ("http://192.168.1.1/", "http://127.0.0.1:8888/", "http://169.254.169.254/latest/meta-data/"):
    text, is_error = call_tool(auth, "fetch", {"url": address})
    check(is_error and "is not a public address" in text, f"[AC-T2] fetch refuses {address}")

# SearXNG answers a "!!" query with a redirect and sharp-search refuses to follow it, so
# this message proves the round trip to SearXNG without contacting a search engine.
text, is_error = call_tool(auth, "search", {"query": "!!w test"})
check(is_error and "shortcuts are not supported" in text, "[AC-T3] search is answered by SearXNG")

with open(TOKEN_FILE, "w") as f:
    f.write(access)

# --- Refresh token rotation --------------------------------------------------------
status, _, body = request("POST", "/.idp/token", {
    "grant_type": "refresh_token", "refresh_token": refresh, "client_id": client_id,
}, form=True)
check(status == 200, "refresh token grant succeeds")
new_refresh = json.loads(body).get("refresh_token", "") if status == 200 else ""
check(bool(new_refresh) and new_refresh != refresh, "[AC-S6] refresh returns a new refresh token")

# A rotated refresh token may be retried during the grace period, so a retry that crosses
# the rotation doesn't sign Claude out. After that, reuse counts as theft and the whole
# grant is revoked.
time.sleep(GRACE_SECONDS + 1)
status, _, _ = request("POST", "/.idp/token", {
    "grant_type": "refresh_token", "refresh_token": refresh, "client_id": client_id,
}, form=True)
check(status in (400, 401), "[AC-S6] a used refresh token is refused after the grace period")
status, _, _ = request("POST", "/.idp/token", {
    "grant_type": "refresh_token", "refresh_token": new_refresh, "client_id": client_id,
}, form=True)
check(status in (400, 401), "[AC-S6] reuse revokes the newer refresh token too")

# Last, because reusing a code makes the server revoke the tokens it issued.
status, _, _ = request("POST", "/.idp/token", {
    "grant_type": "authorization_code", "code": code, "redirect_uri": REDIRECT_URI,
    "client_id": client_id, "code_verifier": verifier,
}, form=True)
check(status == 400, "[AC-S5] an authorization code works only once")

print()
if failures:
    print(f"{len(failures)} check(s) failed")
    sys.exit(1)
print("All checks passed")
