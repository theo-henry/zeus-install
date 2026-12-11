#!/usr/bin/env python3
"""A stand-in for Microsoft sign-in (Entra) and Microsoft Graph, for the integration tests (docs/integrations.md).

Python standard library only. Start: python3 microsoft-standin.py --port 0
It prints one line, {"url": "http://127.0.0.1:<port>"}, and serves until SIGTERM.

One origin serves the login pages (/login/<tenant>/oauth2/v2.0/...), Graph under /v1.0, and the file downloads under /_dl.
Two organizations: the consultant's own and a client's (client.example). Test data only: no real tenant, no real account.

Control endpoints: GET /_standin/calls, POST /_standin/reset, POST /_standin/scenario (see SCENARIO_DEFAULTS).
"""
import argparse
import base64
import json
import re
import secrets
import signal
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlparse

GRAPH_SCOPES = "User.Read Sites.Read.All Files.Read.All openid profile email"
SCENARIO_DEFAULTS = {
    "user": "a",
    "authorize": "ok",
    "scope": GRAPH_SCOPES,
    "tokenExpiresIn": 3600,
    "leak": False,           # search answers also hold a file outside the asked addresses
    "redirectOffHost": False,  # content redirects to a host that is not Microsoft's
    "bigFile": False,        # the file metadata says 30 MB
    "guest": False,          # the account is a guest of the client's organization: no root site, organization or OneDrive
    "forbiddenItem": False,  # the metadata of Notes.txt answers 403
    "noRefresh": False,      # the token answer holds no refresh token (offline_access refused)
    "throttle": False,       # the next Graph call answers 429
}

OWN = "11111111-1111-4111-8111-111111111111"
CLIENT = "22222222-2222-4222-8222-222222222222"
TENANT_OF = {"organizations": OWN, "common": OWN, OWN: OWN, CLIENT: CLIENT, "client.example": CLIENT}
USERS = {
    "a": {"oid": "aaaaaaaa-0000-4000-8000-00000000000a", "name": "Test User A", "mail": "a@own.example"},
    "b": {"oid": "bbbbbbbb-0000-4000-8000-00000000000b", "name": "Test User B", "mail": "b@own.example"},
}
HOSTS = {OWN: "own.sharepoint.test", CLIENT: "client.sharepoint.test"}


def pdf(text):
    """A one-page PDF whose text layer holds `text`, with a correct cross-reference table."""
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        None,
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    stream = ("BT /F1 14 Tf 20 100 Td (%s) Tj ET" % text).encode()
    objects[3] = b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream"
    out = b"%PDF-1.4\n"
    offsets = []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % number + body + b"\nendobj\n"
    start = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    for offset in offsets:
        out += b"%010d 00000 n \n" % offset
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, start)
    return out


def web(tenant, *parts):
    return "https://" + HOSTS[tenant] + "/" + "/".join(quote(part) for part in parts)


def build(tenant):
    """Sites, drives and files of one organization."""
    host = HOSTS[tenant]
    sites = {
        "root": {"id": host + ",r0,r1", "displayName": "Communication site" if tenant == OWN else "Client intranet", "webUrl": "https://" + host},
        "delivery": {"id": host + ",d0,d1", "displayName": "Delivery", "webUrl": web(tenant, "sites", "Delivery")},
        "finance": {"id": host + ",f0,f1", "displayName": "Finance", "webUrl": web(tenant, "sites", "Finance")},
    }
    files = [
        {"drive": "b!delivery", "id": "ITEM1", "name": "Delivery plan.docx", "kind": "docx", "text": "Delivery plan: the invoice process starts in March.",
         "webUrl": web(tenant, "sites", "Delivery", "Shared Documents", "Delivery plan.docx")},
        {"drive": "b!delivery", "id": "ITEM2", "name": "Notes.txt", "kind": "txt", "text": "Notes about the invoice process and its owners.",
         "webUrl": web(tenant, "sites", "Delivery", "Shared Documents", "Notes.txt")},
        {"drive": "b!delivery", "id": "ITEM3", "name": "Report.pdf", "kind": "pdf", "text": "Quarterly report on invoice volume",
         "webUrl": web(tenant, "sites", "Delivery", "Shared Documents", "Report.pdf")},
        {"drive": "b!delivery", "id": "ITEM4", "name": "Logo.png", "kind": "png", "text": "logo",
         "webUrl": web(tenant, "sites", "Delivery", "Shared Documents", "Logo.png")},
        {"drive": "b!delivery", "id": "ITEM7", "name": "Broken.pdf", "kind": "badpdf", "text": "broken",
         "webUrl": web(tenant, "sites", "Delivery", "Shared Documents", "Broken.pdf")},
        {"drive": "b!finance", "id": "ITEM9", "name": "Budget.xlsx", "kind": "xlsx", "text": "Budget invoice totals",
         "webUrl": web(tenant, "sites", "Finance", "Shared Documents", "Budget.xlsx")},
        {"drive": "b!me", "id": "ITEM5", "name": "Acme brief.txt", "kind": "txt", "text": "Acme brief: invoice contacts.",
         "webUrl": "https://own-my.sharepoint.test/personal/a_own_example/Documents/Clients/Acme/Acme%20brief.txt",
         "dir": "/Clients/Acme"},
        # An Office file of OneDrive: Graph can give its viewer page as the web address, so only its drive and path place it in a folder.
        {"drive": "b!me", "id": "ITEM6", "name": "Acme deck.docx", "kind": "docx", "text": "Acme deck: invoice milestones.",
         "webUrl": "https://own-my.sharepoint.test/personal/a_own_example/_layouts/15/Doc.aspx?sourcedoc=%7BABC%7D&file=Acme%20deck.docx&action=default",
         "dir": "/Clients/Acme", "home": "https://own-my.sharepoint.test/personal/a_own_example/Documents/Clients/Acme/Acme%20deck.docx"},
    ]
    folders = [
        {"drive": "b!me", "id": "F1", "name": "Clients", "parent": None, "webUrl": "https://own-my.sharepoint.test/personal/a_own_example/Documents/Clients"},
        {"drive": "b!me", "id": "F2", "name": "Acme", "parent": "F1", "webUrl": "https://own-my.sharepoint.test/personal/a_own_example/Documents/Clients/Acme"},
        {"drive": "b!me", "id": "F3", "name": "Private", "parent": None, "webUrl": "https://own-my.sharepoint.test/personal/a_own_example/Documents/Private"},
    ]
    return sites, files, folders


STATE = {"scenario": dict(SCENARIO_DEFAULTS), "calls": [], "codes": {}, "refresh": {}, "downloads": {}}
LOCK = threading.Lock()


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def jwt(claims):
    return b64(b'{"alg":"none"}') + "." + b64(json.dumps(claims).encode()) + "."


def meta(file, tenant):
    item = {"id": file["id"], "name": file["name"], "webUrl": file["webUrl"], "size": 30 * 1024 * 1024 if STATE["scenario"]["bigFile"] else len(file["text"]),
            "file": {}, "parentReference": {"driveId": file["drive"], "path": "/drives/%s/root:%s" % (file["drive"], file.get("dir", "/Shared Documents"))},
            "lastModifiedDateTime": "2026-12-01T10:00:00Z"}
    return item


def folder_meta(folder):
    return {"id": folder["id"], "name": folder["name"], "webUrl": folder["webUrl"], "folder": {}, "parentReference": {"driveId": folder["drive"]}}


def identity(info, form):
    """The claims of Entra's v2 identity token: `oid` and `name` come only with the `profile` scope, `tid` always."""
    claims = {"tid": info["tenant"]}
    if "profile" in (form.get("scope") or [""])[0].split():
        claims.update({"oid": USERS[info["user"]]["oid"], "name": USERS[info["user"]]["name"]})
    return claims


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=None, headers=None, raw=None, ctype="application/json"):
        data = raw if raw is not None else json.dumps(body if body is not None else {}).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def record(self, method, path, extra=None):
        entry = {"method": method, "path": path, "auth": self.headers.get("Authorization", "")[:7]}
        if extra is not None:
            entry["body"] = extra
        with LOCK:
            STATE["calls"].append(entry)

    def body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    # ---- control and login ----
    def do_POST(self):
        url = urlparse(self.path)
        raw = self.body()
        if url.path == "/_standin/reset":
            with LOCK:
                STATE.update(scenario=dict(SCENARIO_DEFAULTS), calls=[], codes={}, refresh={}, downloads={})
            return self.reply(200, {})
        if url.path == "/_standin/scenario":
            change = json.loads(raw or b"{}")
            with LOCK:
                if change.pop("dropTokens", False):
                    STATE["access"] = {}
                STATE["scenario"].update(change)
            return self.reply(200, {})
        m = re.match(r"^/login/([^/]+)/oauth2/v2\.0/token$", url.path)
        if m:
            return self.token(m.group(1), parse_qs(raw.decode()))
        if url.path == "/v1.0/search/query":
            return self.search(json.loads(raw))
        self.record("POST", url.path)
        self.reply(404, {"error": {"code": "notFound"}})

    def token(self, authority, form):
        scenario = STATE["scenario"]
        grant = (form.get("grant_type") or [""])[0]
        self.record("POST", "/token", {"grant_type": grant, "scope": (form.get("scope") or [""])[0], "client_id": (form.get("client_id") or [""])[0]})
        with LOCK:
            if grant == "authorization_code":
                info = STATE["codes"].pop((form.get("code") or [""])[0], None)
                if info is None or info["redirect"] != (form.get("redirect_uri") or [""])[0]:
                    return self.reply(400, {"error": "invalid_grant"})
            elif grant == "refresh_token":
                info = STATE["refresh"].pop((form.get("refresh_token") or [""])[0], None)
                if info is None:
                    return self.reply(400, {"error": "invalid_grant"})
            else:
                return self.reply(400, {"error": "unsupported_grant_type"})
            refresh = "refresh-" + secrets.token_hex(8)
            if scenario["noRefresh"]:
                access = "access-" + secrets.token_hex(8)
                STATE.setdefault("access", {})[access] = info
                return self.reply(200, {"token_type": "Bearer", "scope": scenario["scope"], "expires_in": scenario["tokenExpiresIn"],
                                        "access_token": access, "id_token": jwt(identity(info, form))})
            access = "access-" + secrets.token_hex(8)
            STATE["refresh"][refresh] = info
            STATE.setdefault("access", {})[access] = info
        user = USERS[info["user"]]
        answer = {"token_type": "Bearer", "scope": scenario["scope"], "expires_in": scenario["tokenExpiresIn"], "access_token": access,
                  "refresh_token": refresh}
        if grant == "authorization_code":
            answer["id_token"] = jwt(identity(info, form))
        self.reply(200, answer)

    def do_GET(self):
        url = urlparse(self.path)
        query = parse_qs(url.query)
        m = re.match(r"^/login/([^/]+)/oauth2/v2\.0/authorize$", url.path)
        if m:
            return self.authorize(m.group(1), query)
        if url.path == "/_standin/calls":
            with LOCK:
                return self.reply(200, STATE["calls"])
        if url.path.startswith("/_dl/"):
            self.record("GET", "/_dl/")
            with LOCK:
                data = STATE["downloads"].get(url.path[5:])
            if self.headers.get("Authorization"):
                return self.reply(400, {"error": "bearer sent to download"})
            if data is None:
                return self.reply(404, {})
            return self.reply(200, raw=data[1], ctype=data[0])
        if url.path.startswith("/v1.0/"):
            return self.graph(url.path[5:], query)
        self.reply(404, {})

    def authorize(self, authority, query):
        scenario = STATE["scenario"]
        self.record("GET", "/authorize", {"authority": authority, "client_id": query.get("client_id", [""])[0],
                                          "scope": query.get("scope", [""])[0], "challenge": bool(query.get("code_challenge"))})
        redirect = query["redirect_uri"][0]
        state = query["state"][0]
        if scenario["authorize"] == "denied":
            location = redirect + "?error=access_denied&error_description=" + quote("AADSTS65001: consent required") + "&state=" + state
        elif scenario["authorize"] == "cancelled":
            location = redirect + "?error=access_denied&error_description=" + quote("The user cancelled") + "&state=" + state
        else:
            tenant = TENANT_OF.get(authority)
            if tenant is None:
                return self.reply(400, {"error": "invalid_request"})
            code = "code-" + secrets.token_hex(8)
            with LOCK:
                STATE["codes"][code] = {"tenant": tenant, "user": scenario["user"], "redirect": redirect}
            location = redirect + "?code=" + code + "&state=" + state
        self.reply(302, {}, headers={"Location": location})

    # ---- Graph ----
    def session(self):
        token = self.headers.get("Authorization", "")[7:]
        with LOCK:
            return STATE.get("access", {}).get(token)

    def graph(self, path, query):
        info = self.session()
        self.record("GET", path + ("?format=pdf" if query.get("format") == ["pdf"] else ""))
        if info is None:
            return self.reply(401, {"error": {"code": "InvalidAuthenticationToken"}})
        tenant = info["tenant"]
        sites, files, folders = build(tenant)
        with LOCK:
            throttled = STATE["scenario"]["throttle"]
            STATE["scenario"]["throttle"] = False
        if throttled:
            return self.reply(429, {"error": {"code": "activityLimitReached"}}, headers={"Retry-After": "7"})
        guest = STATE["scenario"]["guest"] and tenant == CLIENT
        if guest and path == "/organization":
            return self.reply(403, {"error": {"code": "accessDenied"}})
        # SharePoint refuses a B2B guest with 401 and accessDenied while the token is valid.
        if guest and (path == "/sites/root" or path.startswith("/me/drive")):
            return self.reply(401, {"error": {"code": "accessDenied"}})
        if path == "/organization":
            return self.reply(200, {"value": [{"displayName": "Apolix Test Organization" if tenant == OWN else "Client Test Organization"}]})
        if path == "/me":
            user = USERS[info["user"]]
            return self.reply(200, {"id": user["oid"], "displayName": user["name"], "mail": user["mail"]})
        if path == "/sites/root":
            return self.reply(200, sites["root"])
        if path == "/sites":
            return self.reply(200, {"value": [sites["delivery"], sites["finance"], sites["root"]]})
        if path == "/me/drive/root/children":
            return self.reply(200, {"value": [folder_meta(f) for f in folders if f["parent"] is None]})
        m = re.match(r"^/drives/([^/]+)/items/([^/]+)/children$", path)
        if m:
            drive, item = unquote(m.group(1)), unquote(m.group(2))
            return self.reply(200, {"value": [folder_meta(f) for f in folders if f["drive"] == drive and f["parent"] == item]})
        m = re.match(r"^/drives/([^/]+)/items/([^/]+)$", path)
        if m:
            if STATE["scenario"]["forbiddenItem"] and unquote(m.group(2)) == "ITEM2":
                return self.reply(403, {"error": {"code": "accessDenied"}})
            found = self.find(files, folders, unquote(m.group(1)), unquote(m.group(2)))
            return self.reply(200, found) if found else self.reply(404, {"error": {"code": "itemNotFound"}})
        m = re.match(r"^/drives/([^/]+)/items/([^/]+)/content$", path)
        if m:
            return self.content(files, unquote(m.group(1)), unquote(m.group(2)), query)
        m = re.match(r"^/shares/([^/]+)/driveItem$", path)
        if m:
            link = base64.urlsafe_b64decode(unquote(m.group(1))[2:] + "==").decode()
            for file in files:
                if file["webUrl"] == link:
                    return self.reply(200, meta(file, tenant))
            return self.reply(404, {"error": {"code": "itemNotFound"}})
        self.reply(404, {"error": {"code": "notFound"}})

    @staticmethod
    def find(files, folders, drive, item):
        for file in files:
            if file["drive"] == drive and file["id"] == item:
                return meta(file, None)
        for folder in folders:
            if folder["drive"] == drive and folder["id"] == item:
                return folder_meta(folder)
        return None

    def content(self, files, drive, item, query):
        for file in files:
            if file["drive"] == drive and file["id"] == item:
                if file["kind"] == "badpdf":
                    data, ctype = b"%PDF-1.4\n1 0 obj << /Type /Catalog", "application/pdf"
                elif query.get("format") == ["pdf"] or file["kind"] == "pdf":
                    data, ctype = pdf(file["text"]), "application/pdf"
                else:
                    data, ctype = file["text"].encode(), "text/plain"
                token = secrets.token_hex(8)
                with LOCK:
                    STATE["downloads"][token] = (ctype, data)
                origin = "http://" + self.headers["Host"]
                if STATE["scenario"]["redirectOffHost"]:
                    origin = "http://evil.invalid"
                return self.reply(302, {}, headers={"Location": origin + "/_dl/" + token})
        self.reply(404, {"error": {"code": "itemNotFound"}})

    def search(self, body):
        info = self.session()
        query = body["requests"][0]["query"]["queryString"]
        self.record("POST", "/search/query", {"query": query, "entityTypes": body["requests"][0]["entityTypes"]})
        if info is None:
            return self.reply(401, {"error": {"code": "InvalidAuthenticationToken"}})
        with LOCK:
            throttled = STATE["scenario"]["throttle"]
            STATE["scenario"]["throttle"] = False
        if throttled:
            return self.reply(429, {"error": {"code": "activityLimitReached"}}, headers={"Retry-After": "7"})
        _, files, _ = build(info["tenant"])
        addresses = [unquote(a) for a in re.findall(r'path:"((?:[^"\\]|\\.)*)"', query)]
        words = [w.lower() for w in re.findall(r'(?<![:\w])"((?:[^"\\]|\\.)*)"', re.sub(r'path:"(?:[^"\\]|\\.)*"', "", query))]
        hits = []
        for file in files:
            home = file.get("home", file["webUrl"])
            inside = any(home.lower().startswith(a.lower() + "/") or home.lower() == a.lower() for a in addresses)
            leaked = STATE["scenario"]["leak"] and file["drive"] == "b!finance"
            if not (inside or leaked):
                continue
            if all(w in (file["text"] + " " + file["name"]).lower() for w in words):
                resource = meta(file, None)
                hits.append({"hitId": file["id"], "rank": len(hits) + 1, "summary": "The <c0>invoice</c0> process.", "resource": resource})
        self.reply(200, {"value": [{"searchTerms": [], "hitsContainers": [{"hits": hits, "total": len(hits), "moreResultsAvailable": False}]}]})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    signal.signal(signal.SIGTERM, lambda *_: threading.Thread(target=server.shutdown).start())
    print(json.dumps({"url": "http://127.0.0.1:%d" % server.server_address[1]}), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
