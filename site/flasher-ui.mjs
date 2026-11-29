import { RockUsb, ROCKUSB_FILTER } from "./flash/rockusb.mjs";
import { Fastboot, FASTBOOT_FILTER } from "./flash/fastboot.mjs";
import { phaseDownloadMode, phaseFastboot, readLayout } from "./flash/flasher.mjs";
import { isMaskrom, bootRom, fetchLoader } from "./flash/maskrom.mjs";
import { hashStream, hashFile, verifyRelease, matchKnownAsset } from "./flash/verify.mjs";

const $ = (id) => document.getElementById(id);
let rock = null, fb = null, flashFat = null;

const logEl = $("log"); let logStarted = false;
function log(m) { if (!logStarted) { logEl.textContent = ""; logStarted = true; } logEl.textContent += `${new Date().toLocaleTimeString()}  ${m}\n`; logEl.scrollTop = logEl.scrollHeight; }
const status = (id, text, cls = "") => { const e = $(id); e.textContent = text; e.className = "status " + cls; };
const enable = (id, on) => $(id).classList.toggle("off", !on);
const fmt = (n) => n >= 2 ** 30 ? (n / 2 ** 30).toFixed(2) + " GiB" : (n / 2 ** 20).toFixed(0) + " MiB";

if (!("usb" in navigator)) { const u = $("unsupported"); u.hidden = false; u.textContent = "This browser has no WebUSB, so the page cannot talk to the board. Use Chrome, Edge or another Chromium browser."; }
else if (!window.isSecureContext) { const u = $("unsupported"); u.hidden = false; u.textContent = "WebUSB needs a secure (https) page. Open this page over https."; }

// The chosen image as a fresh async iterable of bytes each time it is opened (read once for the layout, then for the data).
let src = null;   // { name, size, open: () => Promise<ReadableStream of the stored bytes> }
function openStream() {
  const cur = src;
  return { async *[Symbol.asyncIterator]() {
    const raw = await cur.open();
    const rs = /\.xz$/i.test(cur.name) ? new window["xz-decompress"].XzReadableStream(raw) : raw;
    const r = rs.getReader();
    try { for (;;) { const { done, value } = await r.read(); if (done) return; yield value; } }
    finally { try { await r.cancel(); } catch {} }
  } };
}

async function accept(s, label) {
  src = s; enable("s3", false); status("fileStatus", "Reading the partition table...");
  try {
    const l = await readLayout(openStream);
    status("fileStatus", `${label}: bootfs ${fmt((l.boot.last - l.boot.first + 1) * 512)}, rootfs ${fmt((l.root.last - l.root.first + 1) * 512)}. Looks right.`, "ok");
    enable("s3", true); log("image accepted: " + label); refreshFlash();
  } catch (err) {
    src = null; status("fileStatus", "That does not look like the Bobcat OS image: " + err.message, "bad");
  }
}

const progress = (got, total) => { const p = $("p0"); p.hidden = false; p.max = total || got || 1; p.value = got; };
const resetImage = () => { src = null; enable("s3", false); $("imageHash").textContent = ""; $("p0").hidden = true; status("fileStatus", ""); refreshFlash(); };

// ---- the project's own release: download, hash, and check against GitHub's record before anything can be flashed
let repoInfo = null, busy = false;
async function useRepo() {
  status("fileStatus", "Looking up the latest release..."); $("prepareImage").disabled = true;
  try {   // never from the browser's cache: Pages lets browsers keep files for 10 minutes
    const r = await fetch("flash/image/info.json?t=" + Date.now(), { cache: "no-store" }); if (!r.ok) throw new Error(r.status); repoInfo = await r.json();
  } catch { repoInfo = null; status("fileStatus", "This site has no release image published yet. Choose a file instead.", "bad"); $("repoInfo").textContent = ""; return; }
  let newer = "";
  try {   // GitHub already knows the newest tag; the site publishes its image a few minutes after the build finishes
    const g = await fetch("https://api.github.com/repos/nmadd57/bobcat-reticulum-node/releases/latest", { cache: "no-store" });
    if (g.ok) { const j = await g.json(); if (j.tag_name && j.tag_name !== repoInfo.tag) newer = j.tag_name; }
  } catch { /* offline or rate limited: the site's own copy is still fine */ }
  $("repoInfo").textContent = `(${repoInfo.tag}, ${fmt(repoInfo.size)} download${newer ? `; ${newer} is newer and still being published here` : ""})`;
  status("fileStatus", "Press Download and verify to fetch the image and check it."); $("prepareImage").disabled = false;
}
async function prepareRepo() {
  if (busy || !repoInfo) return;
  busy = true; $("prepareImage").disabled = true; resetImage();
  try {
    status("fileStatus", `Downloading ${repoInfo.name} (${fmt(repoInfo.size)})...`);
    const r = await fetch("flash/image/" + repoInfo.name + "?v=" + encodeURIComponent(repoInfo.tag), { cache: "no-store" });
    if (!r.ok) throw new Error(`the site answered ${r.status}`);
    const { sha256, blob } = await hashStream(r.body, { keep: true, onProgress: progress, total: repoInfo.size });
    $("imageHash").textContent = "SHA-256 " + sha256;
    status("fileStatus", "Checking it against GitHub's record...");
    const v = await verifyRelease({ sha256, tag: repoInfo.tag, name: repoInfo.name, siteSha256: repoInfo.sha256 ?? null });
    if (v.status === "verified") {
      log(`image verified: ${sha256} matches GitHub's checksum for ${repoInfo.tag}` + (v.siteDiffers ? " (the site's own info file differs; GitHub is the reference)" : ""));
      await accept({ name: repoInfo.name, size: blob.size, open: async () => blob.stream() }, `${repoInfo.name} from release ${repoInfo.tag}, verified against GitHub`);
    } else if (v.status === "mismatch") {
      log("IMAGE REJECTED: " + sha256 + " is not what GitHub records (" + v.expected + ")");
      status("fileStatus", "Do not flash this. The downloaded image does not match the checksum GitHub records for it. The download may be corrupt, or the site's copy is not the release. Try again later.", "bad");
    } else {
      status("fileStatus", `The image downloaded, but it could not be checked: ${v.reason}. Nothing is flashed from an unchecked image; try again.`, "bad");
    }
  } catch (err) { status("fileStatus", "Could not get the image: " + (err.message || err), "bad"); log("error: " + (err.message || err)); }
  finally { busy = false; $("prepareImage").disabled = false; $("p0").hidden = true; }
}

// ---- a file the user chose: hash it, and recognise the project's own images
async function fileChosen() {
  const f = $("file").files[0]; if (!f || busy) return;
  busy = true; resetImage();
  try {
    status("fileStatus", `Reading ${f.name} (${fmt(f.size)})...`);
    const { sha256 } = await hashFile(f, progress);
    $("imageHash").textContent = "SHA-256 " + sha256; $("p0").hidden = true;
    const k = await matchKnownAsset(sha256, f.name);
    if (k.status === "differs") { status("fileStatus", `This has the same name as an official release image but different contents (release ${k.tag}). It may be damaged or altered: do not flash it.`, "bad"); return; }
    const label = k.status === "known" ? `${f.name}: this is the official ${k.asset} of release ${k.tag} (checksum matches GitHub)` : `${f.name} (${fmt(f.size)}): not a published release image; only flash images you trust`;
    await accept({ name: f.name, size: f.size, open: async () => f.stream() }, label);
  } catch (err) { status("fileStatus", "Could not read the file: " + (err.message || err), "bad"); }
  finally { busy = false; $("p0").hidden = true; }
}

function pickSource() {
  const v = document.querySelector('input[name="src"]:checked').value;
  $("repoBox").hidden = v !== "repo"; $("fileBox").hidden = v !== "file";
  resetImage();
  if (v === "repo") useRepo(); else if ($("file").files[0]) fileChosen();
}
document.querySelectorAll('input[name="src"]').forEach((r) => r.addEventListener("change", pickSource));
$("prepareImage").addEventListener("click", prepareRepo);
$("file").addEventListener("change", fileChosen);
useRepo();

$("confirm").addEventListener("change", () => { $("connectRock").disabled = !$("confirm").checked; });

function refreshFlash() { $("flash").disabled = !(fb && src); }
async function pick(filters) { return navigator.usb.requestDevice({ filters }); }

// After the boot ROM stage the board re-enumerates; find it again without asking when the browser remembers it.
async function findLoaderDevice(ms) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const list = (await navigator.usb.getDevices()).filter((d) => d.vendorId === 0x2207 && d.productId === 0x350a && !isMaskrom(d));
    if (list.length) return list[0];
    await new Promise((r) => setTimeout(r, 500));
  }
  return null;
}
$("connectRock").addEventListener("click", async () => {
  try {
    let dev = await pick([ROCKUSB_FILTER]);
    if (isMaskrom(dev)) {   // a unit that has not run U-Boot's download mode: send the loader first
      status("s3status", "The board is in Maskrom. Downloading the loader from Rockchip's public repository...");
      log("device is in Maskrom (bcdDevice 0100, no product name): sending the loader");
      const loader = await fetchLoader(fetch, undefined, log);
      log("loader files verified (SHA-256)"); await bootRom(dev, loader, { log });
      status("s3status", "The loader is running. Waiting for the board to come back...");
      dev = await findLoaderDevice(8000);
      if (!dev) { status("s3status", "The loader is running. Press Connect again and choose the device (it now has a product name).", "ok"); log("loader sent; waiting for the device to be chosen again"); return; }
    }
    rock = new RockUsb(dev); await rock.open();
    const info = await rock.flashInfo(); log(`connected: ${dev.productName || "download mode"}, ${info.sectors} sectors (${fmt(info.sectors * 512)})`);
    status("s3status", `Connected. eMMC ${fmt(info.sectors * 512)}.`, "ok"); $("writeBoot").disabled = false;
  } catch (err) { status("s3status", explain(err), "bad"); log("error: " + err.message); }
});

$("writeBoot").addEventListener("click", async () => {
  $("writeBoot").disabled = true; $("connectRock").disabled = true; $("p1").hidden = false;
  try {
    if (!flashFat) { log("fetching the temporary boot partition"); const r = await fetch("flash/flashmode/fat.img"); if (!r.ok) throw new Error("could not load flash/flashmode/fat.img (" + r.status + ")"); flashFat = new Uint8Array(await r.arrayBuffer()); }
    await phaseDownloadMode({ rock, openStream, flashFat, log, progress: (p) => { $("p1").max = p.total; $("p1").value = p.done; } });
    status("s3status", "Done. The board is restarting into fastboot.", "ok"); enable("s3", false); enable("s4", true); try { $("s4").scrollIntoView({ behavior: "smooth", block: "start" }); } catch (e) {}
  } catch (err) { status("s3status", explain(err), "bad"); log("error: " + err.message); $("writeBoot").disabled = false; $("connectRock").disabled = false; }
});

$("connectFb").addEventListener("click", async () => {
  try {
    const dev = await pick([FASTBOOT_FILTER, { vendorId: 0x18d1, productId: 0x4d00 }]); fb = new Fastboot(dev); fb.log = (t) => log("board: " + t); await fb.open();
    log("connected: fastboot, " + (await fb.getvar("version-bootloader"))); status("s4status", src ? "Connected. Press Flash." : "Connected. Choose an image in step 1, then press Flash.", "ok"); refreshFlash();
  } catch (err) { status("s4status", explain(err), "bad"); log("error: " + err.message); }
});

$("flash").addEventListener("click", async () => {
  const cur = window.bobcatSettings(); if (cur.errors) { status("s4status", "Fix the settings above first (" + cur.errors + " problem(s)).", "bad"); return; }
  $("flash").disabled = true; $("connectFb").disabled = true; $("p2").hidden = false;
  try {
    await phaseFastboot({ fb, openStream, settingsText: window.bobcatSettings().text, log, progress: (p) => { $("phase").textContent = `Writing ${p.label}: ${fmt(p.done)} of ${fmt(p.total)}`; $("p2").max = p.total; $("p2").value = p.done; } });
    $("phase").textContent = ""; status("s4status", "Finished. The board is rebooting into the new system. Remove the cable; on first boot the LED blinks blue while it installs and turns green when done.", "ok");
  } catch (err) { status("s4status", explain(err), "bad"); log("error: " + err.message); $("flash").disabled = false; $("connectFb").disabled = false; }
});

function explain(err) {
  const m = String(err && err.message || err);
  if (/denied|access/i.test(m)) return "The browser cannot open the device. On Linux add the udev rules below; on Windows the device needs the WinUSB driver. (" + m + ")";
  if (/No device selected|NotFound/i.test(m)) return "No device was chosen. Check the board is in the right mode and try again.";
  return m;
}
