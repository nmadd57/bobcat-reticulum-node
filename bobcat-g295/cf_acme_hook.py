#!/usr/bin/env python3
"""certbot manual DNS-01 hook for Cloudflare, using an API token and an explicit zone ID.

    cf_acme_hook.py auth|cleanup CREDENTIALS_FILE

certbot sets CERTBOT_DOMAIN and CERTBOT_VALIDATION. CREDENTIALS_FILE holds `dns_cloudflare_api_token = ...` and
`dns_cloudflare_zone_id = ...` (the same file the certbot Cloudflare plugin reads, root-only). The zone is never looked up
by name, so the token only needs Zone, DNS, Edit on that one zone (no Zone, Zone, Read). Standard library only; the token is
never printed.
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = os.environ.get("BOBCAT_CF_API", "https://api.cloudflare.com/client/v4").rstrip("/")
WAIT = float(os.environ.get("BOBCAT_CF_WAIT", "30"))


def read_credentials(path):
    conf = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            m = re.match(r"\s*([a-z_]+)\s*=\s*(\S+)\s*$", line)
            if m:
                conf[m.group(1)] = m.group(2)
    token, zone = conf.get("dns_cloudflare_api_token"), conf.get("dns_cloudflare_zone_id")
    if not token or not zone or not re.fullmatch(r"[0-9a-f]{32}", zone):
        raise SystemExit("cf_acme_hook: the credentials file needs dns_cloudflare_api_token and a 32-digit dns_cloudflare_zone_id")
    return token, zone


def call(method, path, token, body=None):
    req = urllib.request.Request(API + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            data = json.load(r)
    except urllib.error.HTTPError as e:
        try:
            data = json.load(e)
        except ValueError:
            data = {}
        data.setdefault("success", False)
        data.setdefault("errors", [{"message": "HTTP %d" % e.code}])
    if not data.get("success"):
        msgs = "; ".join(str(x.get("message", x)) for x in data.get("errors", [])) or "unknown error"
        raise SystemExit("cf_acme_hook: Cloudflare refused the request (%s %s): %s" % (method, path.split("?")[0], msgs))
    return data


def main(argv):
    if len(argv) != 3 or argv[1] not in ("auth", "cleanup"):
        raise SystemExit(__doc__)
    token, zone = read_credentials(argv[2])
    domain = os.environ["CERTBOT_DOMAIN"].lstrip("*.")
    value = os.environ["CERTBOT_VALIDATION"]
    name = "_acme-challenge." + domain
    base = "/zones/%s/dns_records" % zone
    if argv[1] == "auth":
        call("POST", base, token, {"type": "TXT", "name": name, "content": value, "ttl": 60})
        time.sleep(WAIT)                      # let the record reach Cloudflare's name servers before Let's Encrypt looks
    else:
        found = call("GET", base + "?" + urllib.parse.urlencode({"type": "TXT", "name": name}), token).get("result", [])
        for rec in found:
            if rec.get("content", "").strip('"') == value:
                call("DELETE", "%s/%s" % (base, rec["id"]), token)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
