// The incremental SHA-256 against Node's own, and the verification decisions against a mocked GitHub.
import { Sha256, sha256Hex } from "../site/flash/sha256.mjs";
import { hashStream, hashFile, githubDigest, verifyRelease, matchKnownAsset } from "../site/flash/verify.mjs";
import { createHash, randomBytes } from "node:crypto";
let failed = 0; const ok = (c, m) => { if (!c) { failed++; console.log("FAIL: " + m); } else console.log("ok:   " + m); };
const ref = (b) => createHash("sha256").update(b).digest("hex");

// known vectors
ok(sha256Hex(new Uint8Array(0)) === "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "the empty message");
ok(sha256Hex(new TextEncoder().encode("abc")) === "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "the standard 'abc' vector");
ok(sha256Hex(new TextEncoder().encode("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")) === "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", "the two-block standard vector");
// lengths around the padding boundaries, hashed whole and in odd chunks
for (const n of [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129, 1000, 65536 + 3]) {
  const b = randomBytes(n); const h = new Sha256(); let o = 0, step = 1;
  while (o < n) { const k = Math.min(step, n - o); h.update(b.subarray(o, o + k)); o += k; step = (step * 3 + 1) % 97 + 1; }
  ok(h.hex() === ref(b), `${n} bytes, fed in uneven chunks, equals node's SHA-256`);
}
const big = randomBytes(40 * 1024 * 1024), t = Date.now(); const bigHash = sha256Hex(big);
ok(bigHash === ref(big), `40 MiB equals node's SHA-256 (took ${Date.now() - t} ms)`);
let threw = false; const done = new Sha256().update(new Uint8Array(3)); done.hex(); try { done.update(new Uint8Array(1)); } catch { threw = true; }
ok(threw, "feeding a finished hash is refused");

// streams
const data = randomBytes(300000), mkStream = (chunk) => new ReadableStream({ start(c) { for (let o = 0; o < data.length; o += chunk) c.enqueue(new Uint8Array(data.subarray(o, o + chunk))); c.close(); } });
let seen = 0; const r1 = await hashStream(mkStream(7777), { keep: true, total: data.length, onProgress: (g) => { seen = g; } });
ok(r1.sha256 === ref(data) && r1.bytes === data.length && seen === data.length && Buffer.compare(Buffer.from(await r1.blob.arrayBuffer()), data) === 0, "hashStream hashes, counts, reports progress and keeps the bytes");
const r2 = await hashStream(mkStream(1000)); ok(r2.sha256 === ref(data) && r2.blob === null, "without keep it hashes only");
const r3 = await hashFile(new Blob([data]), () => {}); ok(r3.sha256 === ref(data), "a File/Blob is hashed too");

// GitHub verification (mocked)
const rel = (digest, name = "img.xz") => async (url) => url.includes("/tags/") ? { ok: true, json: async () => ({ assets: [{ name, digest: digest, size: 5 }] }) } : { ok: true, json: async () => ({ tag_name: "v9", assets: [{ name, digest }] }) };
const good = ref(data), D = "sha256:" + good;
ok((await githubDigest("v9", "img.xz", rel(D))).digest === good, "reads the digest GitHub records for an asset");
let v = await verifyRelease({ sha256: good, tag: "v9", name: "img.xz", siteSha256: good, fetchFn: rel(D) });
ok(v.status === "verified" && !v.siteDiffers, "a matching download is verified");
v = await verifyRelease({ sha256: good, tag: "v9", name: "img.xz", siteSha256: "0".repeat(64), fetchFn: rel(D) });
ok(v.status === "verified" && v.siteDiffers, "it is still verified (GitHub is the reference) but a differing site checksum is noted");
v = await verifyRelease({ sha256: ref(Buffer.from("tampered")), tag: "v9", name: "img.xz", fetchFn: rel(D) });
ok(v.status === "mismatch" && v.expected === good, "a download that differs from GitHub's record is a mismatch");
for (const [label, fetchFn, want] of [["a rate limit", async () => ({ ok: false, status: 403 }), /rate limit/], ["a server error", async () => ({ ok: false, status: 500 }), /500/], ["no network", async () => { throw new Error("offline"); }, /offline/],
  ["an unknown asset", rel(D, "other.xz"), /no asset called/], ["no recorded checksum", rel(null), /no checksum/]]) {
  v = await verifyRelease({ sha256: good, tag: "v9", name: "img.xz", fetchFn });
  ok(v.status === "unavailable" && want.test(v.reason), `${label}: the flash is blocked ("unavailable"), not waved through`);
}
ok((await matchKnownAsset(good, "x.xz", rel(D))).status === "known", "a supplied file equal to a release asset is recognised");
ok((await matchKnownAsset(ref(Buffer.from("x")), "img.xz", rel(D))).status === "differs", "a file named like an asset but with other bytes is flagged");
ok((await matchKnownAsset(ref(Buffer.from("x")), "mine.img", rel(D))).status === "unknown", "an unrelated file is just unknown");
ok((await matchKnownAsset(good, "x", async () => { throw new Error("offline"); })).status === "unknown", "no network: unknown, not an error");
process.exit(failed ? 1 : 0);
