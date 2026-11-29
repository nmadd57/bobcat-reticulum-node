"""Drives the real page in Chromium: the Content-Security-Policy, the image verification against (a mocked) GitHub, the frame
guard and the cookie behaviour. Run: pip install playwright pytest && playwright install chromium && pytest test/browser
Set CHROMIUM_PATH to use a system Chromium."""
import base64
import hashlib
import http.server
import json
import lzma
import os
import re
import socketserver
import struct
import threading
import zlib
from pathlib import Path

import pytest

pytest.importorskip("playwright")
from playwright.sync_api import expect, sync_playwright  # noqa: E402

SITE = Path(__file__).resolve().parents[2] / "site"
TAG, NAME = "v9.9.9", "bobcat-g295-emmc.img.xz"


def make_image():
    """A small raw image with the partition table the page expects (bootfs then rootfs), compressed as .xz."""
    g = bytearray(17408)
    g[510:512] = b"\x55\xaa"
    g[512:520] = b"EFI PART"
    struct.pack_into("<II", g, 520, 0x10000, 92)                      # revision, header size
    struct.pack_into("<QQQQ", g, 536, 1, 5554175, 34, 5554142)        # this/backup header, first/last usable
    struct.pack_into("<QII", g, 584, 2, 128, 128)                     # entries LBA, count, entry size
    for i, (n, a, b) in enumerate([("bootfs", 32768, 557055), ("rootfs", 557056, 5554142)]):
        o = 1024 + i * 128
        g[o:o + 16] = b"\xab" * 16
        g[o + 16:o + 32] = b"\xcd" * 16
        struct.pack_into("<QQ", g, o + 32, a, b)
        g[o + 56:o + 56 + len(n) * 2] = n.encode("utf-16le")
    struct.pack_into("<I", g, 600, zlib.crc32(bytes(g[1024:1024 + 128 * 128])) & 0xFFFFFFFF)
    struct.pack_into("<I", g, 528, 0)
    struct.pack_into("<I", g, 528, zlib.crc32(bytes(g[512:512 + 92])) & 0xFFFFFFFF)
    raw = bytes(g) + os.urandom(65536)
    return lzma.compress(raw, format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32)


XZ = make_image()
XZ_SHA = hashlib.sha256(XZ).hexdigest()


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


@pytest.fixture(scope="session")
def server():
    handler = lambda *a, **k: Quiet(*a, directory=str(SITE), **k)   # noqa: E731
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{httpd.server_address[1]}"
    httpd.shutdown()


@pytest.fixture(scope="session")
def browser():
    with sync_playwright() as p:
        kw = {"args": ["--no-sandbox"]}
        if os.environ.get("CHROMIUM_PATH"):
            kw["executable_path"] = os.environ["CHROMIUM_PATH"]
        b = p.chromium.launch(**kw)
        yield b
        b.close()


def gh_release(digest):
    return {"tag_name": TAG, "assets": [{"name": NAME, "size": len(XZ), "digest": "sha256:" + digest}]}


@pytest.fixture()
def page(browser, server):
    ctx = browser.new_context()
    pg = ctx.new_page()
    pg.add_init_script("window.__csp = []; document.addEventListener('securitypolicyviolation', e => window.__csp.push(e.violatedDirective + ' ' + e.blockedURI));")
    pg.errors = []
    pg.on("pageerror", lambda e: pg.errors.append(str(e)))
    pg.base = server
    yield pg
    ctx.close()


def mock_release(pg, github="ok", digest=XZ_SHA, site_sha=XZ_SHA, image=XZ):
    info = {"tag": TAG, "name": NAME, "size": len(XZ), "sha256": site_sha}
    pg.route("**/flash/image/info.json*", lambda r: r.fulfill(json=info))
    pg.route(f"**/flash/image/{NAME}*", lambda r: r.fulfill(body=image, headers={"Content-Type": "application/octet-stream"}))

    def gh(route):
        if github == "down":
            return route.abort()
        if github == "limit":
            return route.fulfill(status=403, json={"message": "rate limit"})
        route.fulfill(json=gh_release(digest), headers={"Access-Control-Allow-Origin": "*"})
    pg.route("https://api.github.com/**", gh)


def open_page(pg):
    pg.goto(pg.base + "/")
    pg.wait_for_selector("#prepareImage:not([disabled])", timeout=10000)


def test_the_page_runs_under_its_content_security_policy(page):
    mock_release(page)
    open_page(page)
    csp = page.locator('meta[http-equiv="Content-Security-Policy"]').get_attribute("content")
    assert "script-src 'self'" in csp and "unsafe-inline" not in csp and " 'unsafe-eval'" not in csp
    page.click("summary:has-text('VPN')")
    page.fill("#wgConfig", "[Interface]\nPrivateKey = x\n")
    page.click("summary:has-text('Web interface')")
    page.check("#webuiOn")
    page.fill("#webuiPlain", "a web password")
    expect(page.locator("#webuiHash")).to_have_value(re.compile("^pbkdf2-sha256"), timeout=8000)
    assert page.evaluate("window.__csp") == [] and page.errors == []


def test_a_verified_release_image_unlocks_the_next_step(page):
    mock_release(page)
    open_page(page)
    assert "off" in page.get_attribute("#s3", "class")                 # nothing can be flashed before the check
    page.click("#prepareImage")
    expect(page.locator("#fileStatus")).to_contain_text("Looks right", timeout=15000)
    assert "verified against GitHub" in page.inner_text("#fileStatus")
    assert XZ_SHA in page.inner_text("#imageHash")
    assert "off" not in page.get_attribute("#s3", "class")
    assert page.evaluate("window.__csp") == []                         # including the xz decompression (WebAssembly)


def test_a_download_that_differs_from_githubs_record_is_rejected(page):
    mock_release(page, digest="0" * 64)
    open_page(page)
    page.click("#prepareImage")
    expect(page.locator("#fileStatus")).to_contain_text("Do not flash", timeout=15000)
    assert "off" in page.get_attribute("#s3", "class")
    assert "IMAGE REJECTED" in page.locator("#log").text_content()


def test_a_tampered_site_copy_is_rejected_even_if_the_site_info_agrees_with_it(page):
    tampered = XZ[:-20] + b"\x00" * 20
    mock_release(page, image=tampered, site_sha=hashlib.sha256(tampered).hexdigest())   # the site is consistent with itself, not with GitHub
    open_page(page)
    page.click("#prepareImage")
    expect(page.locator("#fileStatus")).to_contain_text("Do not flash", timeout=15000)
    assert "off" in page.get_attribute("#s3", "class")


@pytest.mark.parametrize("mode", ["down", "limit"])
def test_when_github_cannot_confirm_nothing_is_unlocked(page, mode):
    mock_release(page, github=mode)
    open_page(page)
    page.click("#prepareImage")
    expect(page.locator("#fileStatus")).to_contain_text("could not be checked", timeout=15000)
    assert "off" in page.get_attribute("#s3", "class")


def test_a_supplied_file_is_recognised_or_flagged(page, tmp_path):
    mock_release(page)
    open_page(page)
    page.check("#srcFile")
    f = tmp_path / NAME
    f.write_bytes(XZ)
    page.set_input_files("#file", str(f))
    expect(page.locator("#fileStatus")).to_contain_text("Looks right", timeout=15000)
    assert "official" in page.inner_text("#fileStatus")
    other = tmp_path / "mine.img.xz"
    raw = lzma.decompress(XZ)
    other.write_bytes(lzma.compress(raw[:-1] + b"\x01", format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32))
    page.set_input_files("#file", str(other))
    expect(page.locator("#fileStatus")).to_contain_text("not a published release image", timeout=15000)
    tampered = tmp_path / NAME.replace("emmc", "emmc2")
    tampered.write_bytes(b"x")
    same_name = tmp_path / "again" / NAME
    same_name.parent.mkdir()
    same_name.write_bytes(lzma.compress(raw[:-1] + b"\x02", format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32))
    page.set_input_files("#file", str(same_name))
    expect(page.locator("#fileStatus")).to_contain_text("same name as an official", timeout=15000)
    assert "off" in page.get_attribute("#s3", "class")


def test_there_is_no_web_address_option_any_more(page):
    mock_release(page)
    open_page(page)
    assert page.locator("#srcUrl").count() == 0 and page.locator("#url").count() == 0


def test_the_page_refuses_to_run_inside_a_frame(browser, server, tmp_path):
    """Framed, the page either takes over the top window (breaks out) or hides itself; it never stays visible inside the frame."""
    (tmp_path / "framer.html").write_text(f'<iframe id="f" src="{server}/"></iframe>')
    handler = lambda *a, **k: Quiet(*a, directory=str(tmp_path), **k)   # noqa: E731
    other = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=other.serve_forever, daemon=True).start()
    ctx = browser.new_context()
    outer = ctx.new_page()
    outer.goto(f"http://127.0.0.1:{other.server_address[1]}/framer.html")
    outer.wait_for_timeout(2500)
    if outer.url.startswith(server):
        pass                                                       # broke out: the top window now shows the page itself
    else:
        frame = next(fr for fr in outer.frames if fr.url.startswith(server))
        assert frame.evaluate("document.documentElement.style.display") == "none"
    ctx.close()
    other.shutdown()


def test_secrets_are_not_stored_in_the_cookie_unless_the_box_is_ticked(page):
    mock_release(page)
    open_page(page)
    token = "abcdefghijklmnopqrstuvwxyz0123456789ABCD"
    page.click("summary:has-text('Web interface')")
    page.check("#webuiOn")
    page.fill("#webuiPlain", "a web password")
    expect(page.locator("#webuiHash")).to_have_value(re.compile("^pbkdf2-sha256"), timeout=8000)
    page.click("summary:has-text('A trusted certificate')")
    page.fill("#webuiDomain", "bobcat.example.com")
    page.fill("#webuiToken", token)
    page.click("summary:has-text('VPN')")
    key = lambda: base64.b64encode(os.urandom(32)).decode()      # noqa: E731
    page.fill("#wgConfig", f"[Interface]\nPrivateKey = {key()}\nAddress = 10.8.0.2/24\n[Peer]\nPublicKey = {key()}\nAllowedIPs = 10.8.0.0/24\n")
    page.click("summary:has-text('Remember these settings')")
    assert not page.is_checked("#cookieSecrets") and page.is_hidden("#cookieWarn")           # off by default, no warning yet
    page.click("#saveCookie")
    cookie = page.evaluate("decodeURIComponent(document.cookie)")
    assert "bobcat.example.com" in cookie and token not in cookie and "PrivateKey" not in cookie and "pbkdf2" not in cookie
    page.check("#cookieSecrets")
    assert page.is_visible("#cookieWarn") and "Think before you tick" in page.inner_text("#cookieWarn")
    page.click("#saveCookie")
    assert "INCLUDING your secrets" in page.inner_text("#cookieStatus")
    cookie = page.evaluate("decodeURIComponent(document.cookie)")
    assert token in cookie and "PrivateKey" in cookie and "a web password" not in cookie     # the plaintext password is never stored
    page.reload()
    page.wait_for_selector("#prepareImage")
    page.click("summary:has-text('Remember these settings')")
    assert not page.is_checked("#cookieSecrets")                                            # a restore does not re-tick it
    assert "including the secrets saved earlier" in page.inner_text("#cookieStatus")
    page.click("#clearCookie")
    assert page.evaluate("document.cookie") == ""


def test_plain_http_is_sent_to_https_but_localhost_is_left_alone(browser, server):
    ctx = browser.new_context()
    pg = ctx.new_page()
    pg.route("http://bobcat.example/", lambda r: r.fulfill(body="<script>" + (SITE / "guard.js").read_text() + "</script><p>insecure</p>", content_type="text/html"))
    pg.route("https://bobcat.example/", lambda r: r.fulfill(body="<p>secure</p>", content_type="text/html"))
    pg.goto("http://bobcat.example/")
    expect(pg.locator("body")).to_have_text("secure", timeout=5000)
    assert pg.url.startswith("https://bobcat.example/")
    pg.goto(server + "/")                                           # the local test server over http stays as it is
    assert pg.url.startswith("http://127.0.0.1")
    ctx.close()
