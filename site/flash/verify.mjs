// Checking an image before it is flashed: hash it as it arrives and compare with GitHub's own record of the release asset,
// a source that does not depend on this site (or the proxy in front of it).
import { Sha256 } from "./sha256.mjs";

export const REPO = "nmadd57/bobcat-reticulum-node";
const API = "https://api.github.com/repos/" + REPO + "/releases/";

// Read a stream to the end, hashing it; keeps the bytes (as a Blob) when asked.
export async function hashStream(stream, { keep = false, onProgress = () => {}, total = 0 } = {}) {
  const h = new Sha256(), parts = [], r = stream.getReader(); let got = 0;
  try {
    for (;;) {
      const { done, value } = await r.read();
      if (done) break;
      h.update(value); got += value.length; if (keep) parts.push(value);
      onProgress(got, total);
    }
  } finally { try { r.releaseLock(); } catch { /* already released */ } }
  return { sha256: h.hex(), bytes: got, blob: keep ? new Blob(parts) : null };
}

export const hashFile = (file, onProgress) => hashStream(file.stream(), { onProgress, total: file.size });

const hexOf = (d) => { const m = /^sha256:([0-9a-f]{64})$/i.exec(d || ""); return m ? m[1].toLowerCase() : null; };

// GitHub's recorded SHA-256 of one asset of one release. { digest } or { error }.
export async function githubDigest(tag, name, fetchFn = fetch) {
  try {
    const r = await fetchFn(API + "tags/" + encodeURIComponent(tag), { cache: "no-store", headers: { Accept: "application/vnd.github+json" } });
    if (!r.ok) return { error: r.status === 403 || r.status === 429 ? "GitHub's rate limit was reached; try again in a while" : "GitHub answered " + r.status };
    const a = (await r.json()).assets.find((x) => x.name === name);
    if (!a) return { error: `release ${tag} has no asset called ${name}` };
    const digest = hexOf(a.digest);
    return digest ? { digest, size: a.size } : { error: "GitHub has no checksum recorded for that asset" };
  } catch (e) { return { error: "could not reach GitHub (" + (e.message || e) + ")" }; }
}

// The verdict for the release image the site serves. Needs GitHub's answer: a failure to get it blocks the flash.
export async function verifyRelease({ sha256, tag, name, siteSha256 = null, fetchFn = fetch }) {
  const g = await githubDigest(tag, name, fetchFn);
  if (g.error) return { status: "unavailable", reason: g.error };
  if (g.digest !== sha256) return { status: "mismatch", expected: g.digest, actual: sha256 };
  return { status: "verified", expected: g.digest, siteDiffers: siteSha256 !== null && siteSha256 !== sha256 };
}

// For an image the user supplied: does it equal an asset of the latest release? (Best effort; "unknown" is not an error.)
export async function matchKnownAsset(sha256, name, fetchFn = fetch) {
  try {
    const r = await fetchFn(API + "latest", { cache: "no-store", headers: { Accept: "application/vnd.github+json" } });
    if (!r.ok) return { status: "unknown" };
    const j = await r.json();
    for (const a of j.assets || []) {
      const d = hexOf(a.digest);
      if (d === sha256) return { status: "known", tag: j.tag_name, asset: a.name };
    }
    if ((j.assets || []).some((a) => a.name === name)) return { status: "differs", tag: j.tag_name };
    return { status: "unknown" };
  } catch { return { status: "unknown" }; }
}
