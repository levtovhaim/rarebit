// @ts-check
// The page's guard against a version mix during a rollout (ADR 0147). While old and new web pods
// serve side by side, a page from one version can ask a pod of the other version for one of its
// hashed files (assets/index-<hash>.js) and get a 404: without its script, the page stays blank.
// The load balancer's stickiness keeps most loads on one pod (deploy/apps/web); this covers the rest.
//
// This file has a fixed name and is revalidated on every load (nginx.conf), so every version serves
// it, and the page loads it first, as a plain script before its own files: a hashed name or a module
// would have the very problem it handles. It isn't built; its text is the page's (index.html's
// #recover notice, filled in from the locale when the page is built).
//
// - A hashed file of the page fails while the page loads (its script, its stylesheet, a module
//   preload): the notice says the game is being updated, and the page reloads after 1, 2, 4, 8, then
//   every 15 s, for up to 3 minutes from the first failure. Then it stops and offers a button. A
//   reload asks the servers again: a missing file's 404 is never stored (nginx.conf). The seat
//   survives any reload: the game resumes it by its token (src/session.ts).
// - One fails after the page has loaded (a file asked for later): the page is in use, so it never
//   reloads by itself. The notice offers a button.
// The run of reloads is kept in sessionStorage, for this tab, until a load succeeds. Without
// sessionStorage the page can't count its reloads, so it never reloads by itself.
(function () {
  "use strict";

  var KEY = "rarebit.recover";
  /** The wait before each reload of a run: the last one repeats. */
  var DELAYS_MS = [1000, 2000, 4000, 8000, 15000];
  /** After this long from a run's first failure, the page stops reloading by itself. */
  var GIVE_UP_MS = 180000;
  /** A run older than GIVE_UP_MS plus this is over: a failure after it starts a new run. */
  var RUN_ENDS_MS = 60000;
  /** The page's own hashed files, under any path prefix: what nginx.conf's assets location serves. */
  var ASSET_PATH = /\/assets\/[A-Za-z0-9_.-]+$/;

  var loaded = false;
  var handled = false;

  /**
   * The run in sessionStorage: null for none, undefined when sessionStorage can't be used.
   * @returns {{ first: number, tries: number } | null | undefined}
   */
  function readRun() {
    var raw;
    try {
      raw = window.sessionStorage.getItem(KEY);
    } catch (e) {
      return undefined;
    }
    try {
      var value = JSON.parse(raw || "null");
      if (value && typeof value.first === "number" && typeof value.tries === "number") return value;
    } catch (e) {
      // Not a run: start a new one.
    }
    return null;
  }

  /**
   * @param {{ first: number, tries: number } | null} run
   * @returns {boolean} whether it was kept
   */
  function writeRun(run) {
    try {
      if (run) window.sessionStorage.setItem(KEY, JSON.stringify(run));
      else window.sessionStorage.removeItem(KEY);
      return true;
    } catch (e) {
      return false;
    }
  }

  /**
   * The URL of a file whose failure leaves the page without its script or styles, or "".
   * @param {EventTarget | null} target
   */
  function failedFile(target) {
    if (!target || !(/** @type {Node} */ (target).nodeType === 1)) return "";
    var el = /** @type {Element} */ (target);
    var url = "";
    if (el.tagName === "SCRIPT") url = /** @type {HTMLScriptElement} */ (el).src;
    else if (el.tagName === "LINK" && /(^|\s)(stylesheet|modulepreload)(\s|$)/i.test(/** @type {HTMLLinkElement} */ (el).rel))
      url = /** @type {HTMLLinkElement} */ (el).href;
    if (!url) return "";
    try {
      var u = new URL(url, window.location.href);
      return u.origin === window.location.origin && ASSET_PATH.test(u.pathname) ? u.pathname : "";
    } catch (e) {
      return "";
    }
  }

  function reload() {
    writeRun(null);
    window.location.reload();
  }

  /**
   * Shows the notice with one of its messages, and its button for "failed" and "stale". The notice
   * is in the body, which may not be parsed yet when a file in the head fails.
   * @param {"wait" | "failed" | "stale"} message
   */
  function show(message) {
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", function () {
        show(message);
      });
      return;
    }
    var notice = document.getElementById("recover");
    if (!notice) return;
    var parts = notice.querySelectorAll("[data-recover]");
    for (var i = 0; i < parts.length; i++) {
      var part = /** @type {HTMLElement} */ (parts[i]);
      var which = part.getAttribute("data-recover");
      part.hidden = !(which === message || (which === "reload" && message !== "wait"));
    }
    var button = notice.querySelector('[data-recover="reload"]');
    if (button && !button.hasAttribute("data-bound")) {
      button.setAttribute("data-bound", "");
      button.addEventListener("click", reload);
    }
    notice.hidden = false;
  }

  function failed() {
    // The page is in use: a reload now could cost the player an answer half typed.
    if (loaded) return show("stale");
    if (handled) return;
    handled = true;
    var now = Date.now();
    var run = readRun();
    if (run === undefined) return show("failed");
    if (!run || now < run.first || now - run.first > GIVE_UP_MS + RUN_ENDS_MS) run = { first: now, tries: 0 };
    if (now - run.first >= GIVE_UP_MS) return show("failed");
    var delay = DELAYS_MS[Math.min(run.tries, DELAYS_MS.length - 1)];
    if (!writeRun({ first: run.first, tries: run.tries + 1 })) return show("failed");
    show("wait");
    window.setTimeout(function () {
      window.location.reload();
    }, delay);
  }

  // Load errors don't bubble: listen in the capture phase, on the window, before any element exists.
  window.addEventListener(
    "error",
    function (event) {
      if (failedFile(event.target)) failed();
    },
    true,
  );
  // Vite's event for a lazily imported file that failed to load (none today; ADR 0147).
  window.addEventListener("vite:preloadError", failed);
  window.addEventListener("load", function () {
    loaded = true;
    if (!handled) writeRun(null);
  });
})();
