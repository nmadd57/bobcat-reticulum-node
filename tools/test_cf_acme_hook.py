"""The certbot DNS-01 hook for Cloudflare, run as certbot would, against a fake Cloudflare API on localhost."""
import json
import os
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import pytest

HOOK = Path(__file__).resolve().parent.parent / "bobcat-g295" / "cf_acme_hook.py"
ZONE = "0123456789abcdef0123456789abcdef"
TOKEN = "tok_" + "x" * 30


class Fake(BaseHTTPRequestHandler):
    records, seen, fail = [], [], None

    def log_message(self, *a):
        pass

    def _send(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _handle(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n)) if n else None
        Fake.seen.append((self.command, self.path, self.headers.get("Authorization"), body))
        if Fake.fail:
            return self._send(403, {"success": False, "errors": [{"message": Fake.fail}]})
        if not self.path.startswith(f"/client/v4/zones/{ZONE}/dns_records"):
            return self._send(404, {"success": False, "errors": [{"message": "no such zone"}]})
        if self.command == "POST":
            rec = dict(body, id="rec%d" % (len(Fake.records) + 1), content='"%s"' % body["content"])   # the API quotes TXT content
            Fake.records.append(rec)
            return self._send(200, {"success": True, "result": rec})
        if self.command == "GET":
            return self._send(200, {"success": True, "result": list(Fake.records)})
        if self.command == "DELETE":
            Fake.records[:] = [r for r in Fake.records if not self.path.endswith("/" + r["id"])]
            return self._send(200, {"success": True, "result": {}})

    do_GET = do_POST = do_DELETE = _handle


@pytest.fixture()
def api():
    Fake.records, Fake.seen, Fake.fail = [], [], None
    srv = HTTPServer(("127.0.0.1", 0), Fake)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{srv.server_address[1]}/client/v4"
    srv.shutdown()


def run(mode, api, tmp_path, domain="node.example.com", value="challenge-value-1", creds=None):
    cred = tmp_path / "cf.ini"
    cred.write_text(creds if creds is not None else f"dns_cloudflare_api_token = {TOKEN}\ndns_cloudflare_zone_id = {ZONE}\n")
    env = dict(os.environ, BOBCAT_CF_API=api, BOBCAT_CF_WAIT="0", CERTBOT_DOMAIN=domain, CERTBOT_VALIDATION=value)
    return subprocess.run([sys.executable, str(HOOK), mode, str(cred)], env=env, capture_output=True, text=True)


def test_auth_creates_the_txt_record_in_the_given_zone_without_looking_zones_up(api, tmp_path):
    r = run("auth", api, tmp_path)
    assert r.returncode == 0, r.stderr
    assert Fake.records[0]["name"] == "_acme-challenge.node.example.com" and Fake.records[0]["type"] == "TXT"
    assert all(p.startswith(f"/client/v4/zones/{ZONE}/dns_records") for _, p, _, _ in Fake.seen)     # never GET /zones?name=
    assert all(a == "Bearer " + TOKEN for _, _, a, _ in Fake.seen)


def test_cleanup_removes_only_the_matching_record(api, tmp_path):
    run("auth", api, tmp_path, value="one")
    run("auth", api, tmp_path, value="two")
    assert len(Fake.records) == 2
    r = run("cleanup", api, tmp_path, value="one")
    assert r.returncode == 0, r.stderr
    assert [x["content"] for x in Fake.records] == ['"two"']          # compared without the quotes the API adds


def test_a_wildcard_name_uses_the_base_domain(api, tmp_path):
    run("auth", api, tmp_path, domain="*.example.com")
    assert Fake.records[0]["name"] == "_acme-challenge.example.com"


def test_cloudflares_refusal_is_reported_and_the_token_never_printed(api, tmp_path):
    Fake.fail = "Authentication error"
    r = run("auth", api, tmp_path)
    assert r.returncode != 0 and "Authentication error" in r.stderr
    assert TOKEN not in r.stderr and TOKEN not in r.stdout


@pytest.mark.parametrize("creds", ["dns_cloudflare_api_token = %s\n" % TOKEN, "dns_cloudflare_zone_id = %s\n" % ZONE,
                                   "dns_cloudflare_api_token = %s\ndns_cloudflare_zone_id = notahexid\n" % TOKEN])
def test_incomplete_credentials_are_refused_before_any_request(api, tmp_path, creds):
    r = run("auth", api, tmp_path, creds=creds)
    assert r.returncode != 0 and "zone_id" in r.stderr and Fake.seen == []
