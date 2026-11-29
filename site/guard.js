// Loaded first. A page that handles secrets must only run over HTTPS and must not run inside someone else's frame
// (a <meta> Content-Security-Policy cannot say frame-ancestors, so it is done here).
(function () {
  "use strict";
  var local = /^(localhost|127\.0\.0\.1|\[::1\])$/.test(location.hostname);
  if (location.protocol === "http:" && !local) { location.replace("https:" + location.href.substring(location.protocol.length)); return; }
  if (window.top !== window.self) {
    try { window.top.location = window.self.location; } catch (e) { /* cross-origin parent: hide instead */ }
    document.documentElement.style.display = "none";
  }
})();
