(function () {
  "use strict";
  // A page that handles secrets must not be framed (a CSP meta tag cannot say frame-ancestors): break out, or hide.
  if (window.top !== window.self) { try { window.top.location = window.self.location; } catch (e) { /* cross-origin parent */ } document.documentElement.style.display = "none"; }
  const $ = (id) => document.getElementById(id);
  const form = $("f");
  const FIELDS = ["wifiSsid", "wifiPass", "ethAddress", "ethGateway", "ethDns", "hostname", "timezone", "sshKeys", "github", "rootHash", "userName", "userHash", "userKeys", "userGithub", "webuiHash", "webuiPort", "webuiDomain", "webuiToken", "webuiEmail", "wgConfig", "wgIface",
    "bandwidth", "sf", "cr", "txpower", "ifacName", "ifacPass", "mode", "tcpClients", "tcpPort", "reboot"];

  // option lists
  for (let n = 7; n <= 12; n++) $("sf").add(new Option("SF" + n, n, false, n === 8));
  for (let n = 12; n <= 16; n++) $("txpower").add(new Option(n + " dBm", n, false, n === 14));
  try {
    const zones = (Intl.supportedValuesOf && Intl.supportedValuesOf("timeZone")) || [];
    zones.forEach((z) => $("tzs").appendChild(Object.assign(document.createElement("option"), { value: z })));
    const mine = Intl.DateTimeFormat().resolvedOptions().timeZone;
    if (mine && !$("timezone").value) $("timezone").placeholder = mine;
  } catch (e) { /* the field still accepts typing */ }

  function values() {
    const v = { wifi: $("wifi").checked, wifiHidden: $("wifiHidden").checked, wifiOpen: $("wifiOpen").checked,
      ethMode: $("ethMode").value, skipWizard: $("skipWizard").checked, transportOff: $("transportOff").checked,
      recovery: $("recovery").checked, userSudo: $("userSudo").checked, webui: $("webuiOn").checked };
    FIELDS.forEach((k) => { v[k] = $(k).value; });
    const mhz = $("frequencyMhz").value.trim();
    v.frequency = /^\d+(\.\d+)?$/.test(mhz) ? String(Math.round(parseFloat(mhz) * 1e6)) : "x" + mhz;
    return v;
  }

  let last = { text: "", errors: [], empty: true };
  function update() {
    $("wifiBox").hidden = !$("wifi").checked;
    $("userBox").hidden = !$("userOn").checked;
    $("webuiBox").hidden = !$("webuiOn").checked;
    { const wp = $("webuiPort").value.trim(), dom = $("webuiDomain").value.trim().toLowerCase(), port = /^\d{1,5}$/.test(wp) ? wp : "443"; $("webuiUrl").textContent = "https://" + (dom || "<hostname>") + (port === "443" ? "" : ":" + port) + "/"; }
    $("passRow").hidden = $("wifiOpen").checked;
    $("ethBox").hidden = $("ethMode").value !== "static";
    $("rebootBox").hidden = !$("recovery").checked;
    const vals = values(); if (!$("userOn").checked) { vals.userName = ""; vals.userHash = ""; vals.userKeys = ""; vals.userGithub = ""; vals.userSudo = false; }
    if (!$("webuiOn").checked) { vals.webui = false; vals.webuiHash = ""; vals.webuiPort = ""; vals.webuiDomain = ""; vals.webuiToken = ""; vals.webuiEmail = ""; }
    last = BobcatConfig.build(vals);
    document.querySelectorAll(".err").forEach((e) => { e.textContent = ""; });
    document.querySelectorAll(".invalid").forEach((e) => e.classList.remove("invalid"));
    last.errors.forEach(({ field, message }) => {
      const el = document.querySelector('.err[data-for="' + field + '"]');
      if (el && !el.textContent) el.textContent = message;
      const input = $(field === "frequency" ? "frequencyMhz" : field);
      if (input) input.classList.add("invalid");
    });
    // The preview hides secrets (it may be on screen or in a screenshot); Download, Copy and the flasher use the real text.
    $("out").textContent = last.text.replace(/^(\s*(?:WIFI_PASS|IFAC_PASSPHRASE|CLOUDFLARE_API_TOKEN|WIREGUARD_CONFIG_B64)\s*=).+$/gm, "$1********");
    const s = $("status");
    const blocked = last.errors.length > 0 || last.empty;
    s.className = "status " + (last.errors.length ? "bad" : last.empty ? "" : "ok");
    s.textContent = last.errors.length ? last.errors.length + " thing(s) to fix before you can download"
      : last.empty ? "Nothing set yet. The install still works with defaults and a network cable." : "Settings look valid.";
    $("dl").disabled = blocked; $("copy").disabled = blocked;
  }
  form.addEventListener("input", update);
  form.addEventListener("change", update);
  form.addEventListener("submit", (e) => e.preventDefault());
  $("showPass").addEventListener("change", () => { $("wifiPass").type = $("showPass").checked ? "text" : "password"; });

  $("showRoot").addEventListener("change", () => { $("rootPlain").type = $("showRoot").checked ? "text" : "password"; });
  $("rootPlain").addEventListener("input", () => {
    const pw = $("rootPlain").value;
    $("rootHash").value = pw ? Sha512Crypt.make(pw) : "";
    update();
  });

  let webuiToken = 0, webuiTimer;
  $("showWebui").addEventListener("change", () => { $("webuiPlain").type = $("showWebui").checked ? "text" : "password"; });
  $("webuiPlain").addEventListener("input", () => {
    const mine = ++webuiToken, pw = $("webuiPlain").value;
    $("webuiHash").value = ""; update();
    clearTimeout(webuiTimer);
    if (!pw) return;
    webuiTimer = setTimeout(async () => {
      try { const h = await WebuiHash.make(pw); if (mine === webuiToken) { $("webuiHash").value = h; update(); } }
      catch (e) { if (mine === webuiToken) { document.querySelector('.err[data-for="webuiHash"]').textContent = "this browser cannot hash passwords here (it needs https)"; } }
    }, 250);
  });
  $("showToken").addEventListener("change", () => { $("webuiToken").type = $("showToken").checked ? "text" : "password"; });
  $("wgFile").addEventListener("change", async () => {
    const f = $("wgFile").files[0]; if (!f) return;
    if (f.size > 16384) { $("wgConfig").value = ""; document.querySelector('.err[data-for="wgConfig"]').textContent = "that file is too big for a WireGuard config"; return; }
    $("wgConfig").value = await f.text(); update();
  });
  $("showUser").addEventListener("change", () => { $("userPlain").type = $("showUser").checked ? "text" : "password"; });
  $("userPlain").addEventListener("input", () => { const pw = $("userPlain").value; $("userHash").value = pw ? Sha512Crypt.make(pw) : ""; update(); });

  // Best effort: ask GitHub's API (which allows browser requests) whether the users exist and have keys.
  let ghTimer;
  $("github").addEventListener("input", () => {
    clearTimeout(ghTimer);
    const names = $("github").value.split(",").map((x) => x.trim()).filter(Boolean);
    const st = $("ghStatus"); st.className = "status"; st.textContent = "";
    if (!names.length || BobcatConfig.checks.github($("github").value)) return;
    ghTimer = setTimeout(async () => {
      const parts = [];
      let bad = false;
      for (const u of names) {
        try {
          const r = await fetch("https://api.github.com/users/" + encodeURIComponent(u) + "/keys");
          if (r.status === 404) { parts.push(u + ": no such user"); bad = true; }
          else if (!r.ok) { parts.push(u + ": could not check"); }
          else { const k = await r.json(); if (!k.length) { parts.push(u + ": has no SSH keys"); bad = true; } else parts.push(u + ": " + k.length + " key(s)"); }
        } catch (e) { parts.push(u + ": could not check (offline?)"); }
      }
      st.className = "status " + (bad ? "bad" : "ok"); st.textContent = parts.join(" · ");
    }, 600);
  });

  $("dl").addEventListener("click", () => {
    if (last.errors.length || last.empty) return;
    const blob = new Blob([last.text], { type: "text/plain;charset=utf-8" });
    const a = Object.assign(document.createElement("a"), { href: URL.createObjectURL(blob), download: "bobcat-install.conf" });
    document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 2000);
  });
  $("copy").addEventListener("click", async () => {
    try { await navigator.clipboard.writeText(last.text); $("copy").textContent = "Copied"; }
    catch (e) { $("copy").textContent = "Select the text and copy it"; }
    setTimeout(() => { $("copy").textContent = "Copy"; }, 1800);
  });

  // Remember the form in a cookie (this browser only). Passwords stay out unless asked for.
  const COOKIE = "bobcat_settings", SECRET_IDS = ["wifiPass", "ifacPass", "rootHash", "userHash", "webuiHash", "webuiToken", "wgConfig"], NEVER_IDS = ["rootPlain", "userPlain", "webuiPlain"];   // the plaintext root password is never stored; its hash is enough
  const cookieGet = () => { const m = document.cookie.split("; ").find((c) => c.startsWith(COOKIE + "=")); try { return m ? JSON.parse(decodeURIComponent(m.slice(COOKIE.length + 1))) : null; } catch (e) { return null; } };
  function cookieStatus(text, cls) { const e = $("cookieStatus"); e.textContent = text; e.className = "status " + (cls || ""); }
  $("saveCookie").addEventListener("click", () => {
    const withSecrets = $("cookieSecrets").checked, data = { secrets: withSecrets, v: {} };
    form.querySelectorAll("input[id], select[id], textarea[id]").forEach((el) => {
      if (["file", "button", "submit"].includes(el.type) || el.id === "showPass" || el.id === "showRoot" || el.id === "showUser" || el.id === "showWebui" || el.id === "showToken") return;
      if (NEVER_IDS.includes(el.id) || (SECRET_IDS.includes(el.id) && !withSecrets)) return;
      data.v[el.id] = el.type === "checkbox" ? el.checked : el.value;
    });
    const text = encodeURIComponent(JSON.stringify(data));
    if (text.length > 3800) { cookieStatus("Too big for a cookie (about 4 KB). Remove some SSH keys, or download the file instead.", "bad"); return; }
    document.cookie = COOKIE + "=" + text + "; max-age=31536000; path=/; SameSite=Strict" + (location.protocol === "https:" ? "; Secure" : "");
    cookieStatus(cookieGet() ? "Saved for a year in this browser" + (withSecrets ? ", INCLUDING your secrets. Use Forget saved settings when you are done." : ". Secrets are not included.") : "The browser refused to store the cookie.", cookieGet() ? (withSecrets ? "bad" : "ok") : "bad");
  });
  $("cookieSecrets").addEventListener("change", () => { $("cookieWarn").hidden = !$("cookieSecrets").checked; });
  $("clearCookie").addEventListener("click", () => {
    document.cookie = COOKIE + "=; max-age=0; path=/; SameSite=Strict"; cookieStatus("Saved settings removed.", "ok");
  });
  (function restore() {
    const data = cookieGet(); if (!data || !data.v) return;
    for (const [id, val] of Object.entries(data.v)) {
      const el = document.getElementById(id); if (!el || !form.contains(el) || NEVER_IDS.includes(id)) continue;
      if (el.type === "checkbox") el.checked = !!val; else el.value = val;
    }
    form.dispatchEvent(new Event("change"));
    // The box to save secrets always starts unticked, even after a restore: saving them again must be a fresh choice.
    cookieStatus(data.secrets ? "Settings restored from this browser, including the secrets saved earlier. They stay in this browser until you press Forget saved settings." : "Settings restored from this browser's cookie.", data.secrets ? "bad" : "ok");
  })();
  window.bobcatSettings = () => ({ text: last.errors.length ? "" : last.text, errors: last.errors.length });
  update();
})();
