// Video Downloader Companion — Native Inline Player-Bar Integration
// Blends seamlessly into YouTube (thin-line pill) & Bilibili (solid rounded toolbar item),
// plus a generic Material 3 style fallback — all fully adapted to Light & Dark modes.

(() => {
  const BTN_ID = "vd-inline-download-btn";

  // 1. YouTube official thin-line outline aesthetic (matches Like / Share / Save strokes)
  const SVG_YOUTUBE =
    '<svg viewBox="0 0 24 24" aria-hidden="true" fill="none" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round">' +
    '<path d="M12 4v11.5"/>' +
    '<path d="M7.25 11.25 12 16l4.75-4.75"/>' +
    '<path d="M5.5 19.5h13"/>' +
    "</svg>";

  // 2. Bilibili chunky solid rounded silhouette (matches Like / Coin / Star / Share visual weight)
  const SVG_BILIBILI =
    '<svg viewBox="0 0 28 28" aria-hidden="true" fill="currentColor">' +
    '<path d="M14 4.2c1.25 0 2.25 1 2.25 2.25v6.45h2.45c1.18 0 1.82 1.38 1.06 2.28l-4.7 5.55a1.38 1.38 0 0 1-2.12 0l-4.7-5.55c-.76-.9-.12-2.28 1.06-2.28h2.45V6.45C11.75 5.2 12.75 4.2 14 4.2Z"/>' +
    '<rect x="5.2" y="21.2" width="17.6" height="3.2" rx="1.6"/>' +
    "</svg>";

  // 3. Generic clean Material 3 download glyph
  const SVG_GENERIC =
    '<svg viewBox="0 0 24 24" aria-hidden="true" fill="currentColor">' +
    '<path d="M12 3.5a1 1 0 0 1 1 1v9.09l2.8-2.8a1 1 0 1 1 1.4 1.42l-4.5 4.5a1 1 0 0 1-1.4 0l-4.5-4.5a1 1 0 1 1 1.4-1.42l2.8 2.8V4.5a1 1 0 0 1 1-1ZM5.5 18.5a1 1 0 0 1 1-1h11a1 1 0 1 1 0 2h-11a1 1 0 0 1-1-1Z"/>' +
    "</svg>";

  let toastTimer = null;

  function isExtensionAlive() {
    try {
      return !!(typeof chrome !== "undefined" && chrome.runtime && chrome.runtime.id);
    } catch {
      return false;
    }
  }

  function parseRgbLuminance(colorStr) {
    if (!colorStr) return null;
    const m = colorStr.match(/rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)(?:\s*,\s*([0-9.]+))?\s*\)/i);
    if (!m) return null;
    const alpha = m[4] !== undefined ? parseFloat(m[4]) : 1;
    if (alpha < 0.15) return null;
    const r = parseInt(m[1], 10) / 255;
    const g = parseInt(m[2], 10) / 255;
    const b = parseInt(m[3], 10) / 255;
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  }

  function detectPageTheme() {
    const host = window.location.hostname.toLowerCase();

    // Explicit YouTube dark attributes
    if (host.includes("youtube.com")) {
      if (document.documentElement.hasAttribute("dark") || document.querySelector("ytd-app[dark]")) {
        return "dark";
      }
      const appEl = document.querySelector("ytd-app") || document.body;
      const lum = appEl ? parseRgbLuminance(getComputedStyle(appEl).backgroundColor) : null;
      if (lum !== null) return lum < 0.45 ? "dark" : "light";
      return window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
    }

    // Bilibili dark plugins / native dark mode / body luminance (covers /video/, /bangumi/play/, /list/, /cheese/)
    if (host.includes("bilibili.com")) {
      const candidates = [
        document.querySelector("#arc_toolbar_report"),
        document.querySelector("#playlistToolbar"),
        document.querySelector(".player-left-components .toolbar"),
        document.querySelector(".plp-l"),
        document.querySelector(".video-container-v1"),
        document.querySelector("#__next"),
        document.querySelector("#app"),
        document.body,
        document.documentElement
      ];
      for (const el of candidates) {
        if (!el) continue;
        const lum = parseRgbLuminance(getComputedStyle(el).backgroundColor);
        if (lum !== null) return lum < 0.45 ? "dark" : "light";
      }
      if (
        document.documentElement.classList.contains("dark") ||
        document.documentElement.getAttribute("data-theme") === "dark" ||
        document.body.classList.contains("dark")
      ) {
        return "dark";
      }
      return window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
    }

    // Generic luminance detection
    const bodyLum = parseRgbLuminance(getComputedStyle(document.body).backgroundColor);
    if (bodyLum !== null) return bodyLum < 0.45 ? "dark" : "light";
    return window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
  }

  function applyThemeToElements() {
    const theme = detectPageTheme();
    const isDark = theme === "dark";
    const btn = document.getElementById(BTN_ID);
    if (btn) {
      btn.classList.toggle("vd-dark", isDark);
      btn.classList.toggle("vd-light", !isDark);
      btn.dataset.vdTheme = theme;

      // On Bilibili, sample exact live resting color & icon size of adjacent Share/Like button for 100% seamless match
      if (btn.classList.contains("vd-bili-btn")) {
        const neighbor =
          document.querySelector("#arc_toolbar_report .video-share-wrap") ||
          document.querySelector("#arc_toolbar_report .video-like") ||
          document.querySelector("#playlistToolbar .video-share-wrap") ||
          document.querySelector(".video-toolbar-left-item") ||
          document.querySelector("#share-container-id") ||
          document.querySelector("#like_info") ||
          document.querySelector(".toolbar .toolbar-left .like") ||
          document.querySelector(".toolbar .toolbar-left > span");
        if (neighbor) {
          const c = getComputedStyle(neighbor).color;
          if (c && c !== "rgba(0, 0, 0, 0)") {
            btn.style.setProperty("--vd-bili-fg", c);
          }
          const refSvg =
            document.querySelector("#arc_toolbar_report .video-coin-icon") ||
            document.querySelector("#arc_toolbar_report .video-toolbar-item-icon") ||
            document.querySelector("#ogv_weslie_tool_coin_info svg.icon") ||
            document.querySelector("#share-container-id svg.icon") ||
            neighbor.querySelector("svg");
          if (refSvg) {
            const rect = refSvg.getBoundingClientRect();
            const px = Math.round(Math.max(rect.width, rect.height));
            if (px >= 24 && px <= 40) {
              btn.style.setProperty("--vd-bili-icon-sz", `${px}px`);
            }
          }
        }
      }
    }
    const toast = document.getElementById("vd-snackbar-el");
    if (toast) {
      toast.classList.toggle("vd-dark", isDark);
      toast.classList.toggle("vd-light", !isDark);
    }
    return theme;
  }

  function showSnackbar(text, isError = false) {
    let el = document.getElementById("vd-snackbar-el");
    if (!el) {
      el = document.createElement("div");
      el.id = "vd-snackbar-el";
      el.className = "vd-snackbar";
      el.innerHTML = '<span class="vd-snackbar-dot"></span><span class="vd-snackbar-msg"></span>';
      document.body.appendChild(el);
    }
    const isDark = detectPageTheme() === "dark";
    el.classList.toggle("vd-dark", isDark);
    el.classList.toggle("vd-light", !isDark);
    el.classList.toggle("vd-err", !!isError);
    el.querySelector(".vd-snackbar-msg").textContent = text;
    requestAnimationFrame(() => el.classList.add("vd-show"));
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      el.classList.remove("vd-show");
    }, isError ? 4200 : 2600);
  }

  function triggerDownload(btn, mode = "window") {
    if (btn && btn.dataset.busy === "1") return;
    if (!isExtensionAlive()) {
      showSnackbar("插件刚刚更新，请按 F5 刷新当前页面后再点击下载", true);
      return;
    }
    if (btn) btn.dataset.busy = "1";
    const theme = detectPageTheme();

    try {
      chrome.runtime.sendMessage(
        {
          type: "VD_LAUNCH",
          url: window.location.href,
          title: document.title || "",
          mode,
          theme
        },
        (res) => {
          try {
            if (btn) btn.dataset.busy = "0";
            if (!isExtensionAlive() || chrome.runtime.lastError) {
              showSnackbar("插件刚刚更新，请按 F5 刷新当前页面后再点击下载", true);
              return;
            }
            if (res && res.ok) {
              let msg = res.cookieSynced
                ? "已唤起极简下载窗口 · 已同步当前站登录态 Cookie"
                : "已唤起极简下载窗口";
              if (res.actionTaken === "focused") {
                msg = "该视频已在下载窗口中，已为您置顶";
              } else if (res.actionTaken === "queued") {
                msg = res.cookieSynced
                  ? "原任务继续后台运行 · 已载入新视频并同步 Cookie"
                  : "原任务继续后台运行 · 已将新视频载入当前窗口";
              } else if (res.actionTaken === "replaced") {
                msg = res.cookieSynced
                  ? "已切换至当前视频 · 已同步登录态 Cookie"
                  : "已切换至当前视频";
              }
              showSnackbar(msg, false);
            } else if (res && res.notRegistered) {
              showSnackbar("尚未关联本地下载器：请打开启动器按 [B] 一键关联浏览器", true);
            } else {
              showSnackbar(`唤起失败：${(res && res.error) || "请检查本地下载器配置"}`, true);
            }
          } catch {
            if (btn) btn.dataset.busy = "0";
            showSnackbar("插件刚刚更新，请按 F5 刷新当前页面后再点击下载", true);
          }
        }
      );
    } catch {
      if (btn) btn.dataset.busy = "0";
      showSnackbar("插件刚刚更新，请按 F5 刷新当前页面后再点击下载", true);
    }
  }

  function createButton(siteKind) {
    const btn = document.createElement("button");
    btn.id = BTN_ID;
    btn.type = "button";
    const cls =
      siteKind === "youtube"
        ? "vd-yt-btn"
        : siteKind === "bilibili"
          ? "vd-bili-btn"
          : "vd-generic-btn";
    const svg =
      siteKind === "youtube"
        ? SVG_YOUTUBE
        : siteKind === "bilibili"
          ? SVG_BILIBILI
          : SVG_GENERIC;
    btn.className = cls;
    btn.title = "视频下载器（点击下载当前视频）";
    btn.setAttribute("aria-label", "视频下载器");
    btn.innerHTML = svg;
    btn.addEventListener("click", (e) => {
      if (!e.isTrusted) return;
      e.preventDefault();
      e.stopPropagation();
      triggerDownload(btn, "window");
    });
    return btn;
  }

  function isYouTubeWatchPage() {
    return (
      /(^|\.)youtube\.com$/i.test(window.location.hostname) &&
      (window.location.pathname === "/watch" || window.location.pathname.startsWith("/shorts/"))
    );
  }

  function isBilibiliVideoPage() {
    if (!/(^|\.)bilibili\.com$/i.test(window.location.hostname)) return false;
    if (/^\/(video|bangumi\/play|list|medialist\/play|cheese\/play|festival)\//i.test(window.location.pathname)) {
      return true;
    }
    return !!(
      document.querySelector("#arc_toolbar_report") ||
      document.querySelector("#playlistToolbar") ||
      document.querySelector(".player-left-components .toolbar .toolbar-left") ||
      document.querySelector("#like_info")
    );
  }

  function findBilibiliToolbar() {
    // 1. Standard /video/ & /list/ pages (Vue video-toolbar-container)
    const outerBar =
      document.querySelector("#arc_toolbar_report .video-toolbar-left") ||
      document.querySelector("#playlistToolbar .video-toolbar-left") ||
      document.querySelector(".video-toolbar-container .video-toolbar-left") ||
      document.querySelector(".video-toolbar-left");
    if (outerBar) return { container: outerBar, kind: "outer" };

    // 2. Bangumi / 影视 / 纪录片 (/bangumi/play/) Next.js player (.toolbar > .toolbar-left containing 一起看)
    const bangumiBar =
      document.querySelector(".player-left-components .toolbar .toolbar-left") ||
      document.querySelector(".plp-l .toolbar .toolbar-left") ||
      document.querySelector(".toolbar > .toolbar-left") ||
      document.querySelector("#toolbar_module .toolbar-left");
    if (bangumiBar) return { container: bangumiBar, kind: "bangumi" };

    // 3. Fallback: walk up from Like / Share / Watch-Together anchor
    const anchor =
      document.querySelector("#watch_together_tab") ||
      document.querySelector("#share-container-id") ||
      document.querySelector("#like_info") ||
      document.querySelector(".video-share-wrap") ||
      document.querySelector(".video-like");
    if (anchor) {
      const bar =
        anchor.closest(".video-toolbar-left") ||
        anchor.closest(".toolbar-left") ||
        anchor.closest(".video-toolbar-left-main");
      if (bar) {
        const k = bar.classList.contains("toolbar-left") ? "bangumi" : "outer";
        return { container: bar, kind: k };
      }
    }
    return null;
  }

  function injectYouTube() {
    if (!isYouTubeWatchPage()) {
      const old = document.getElementById(BTN_ID);
      if (old) old.remove();
      return;
    }
    const container =
      document.querySelector("ytd-watch-metadata #top-level-buttons-computed") ||
      document.querySelector("#actions #top-level-buttons-computed") ||
      document.querySelector("ytd-watch-metadata #actions-inner #menu #top-level-buttons-computed") ||
      document.querySelector("ytd-watch-metadata ytd-menu-renderer");
    if (!container) return;
    const existing = container.querySelector(`#${BTN_ID}`);
    if (existing && existing.offsetWidth > 0 && existing.offsetParent !== null) {
      applyThemeToElements();
      return;
    }

    const stray = document.getElementById(BTN_ID);
    if (stray) stray.remove();
    container.appendChild(createButton("youtube"));
    applyThemeToElements();
  }

  function injectBilibili() {
    if (!isBilibiliVideoPage()) {
      const old = document.getElementById(BTN_ID);
      if (old) old.remove();
      return;
    }
    const found = findBilibiliToolbar();
    if (!found || !found.container) return;
    const { container, kind } = found;

    const existing = container.querySelector(`:scope > #${BTN_ID}`);
    if (existing && existing.offsetWidth > 0 && existing.offsetParent !== null) {
      existing.classList.toggle("vd-bili-outer", kind === "outer");
      existing.classList.toggle("vd-bili-bangumi", kind === "bangumi");
      // Keep positioned at the right end of the left toolbar (after "一起看" or late-hydrated items)
      if (container.lastElementChild !== existing) {
        container.appendChild(existing);
      }
      applyThemeToElements();
      return;
    }

    const stray = document.getElementById(BTN_ID);
    if (stray) stray.remove();
    const btn = createButton("bilibili");
    if (kind === "outer") btn.classList.add("vd-bili-outer");
    if (kind === "bangumi") btn.classList.add("vd-bili-bangumi");
    container.appendChild(btn);
    applyThemeToElements();
  }

  let debounceId = null;
  let hrefTimer = null;
  let domObserver = null;
  let themeObserver = null;
  let disposed = false;

  function cleanupDeadContext() {
    if (disposed) return;
    disposed = true;
    clearTimeout(debounceId);
    clearTimeout(toastTimer);
    if (hrefTimer) clearInterval(hrefTimer);
    try { if (domObserver) domObserver.disconnect(); } catch {}
    try { if (themeObserver) themeObserver.disconnect(); } catch {}
  }

  function scheduleInject() {
    if (disposed || !isExtensionAlive()) {
      cleanupDeadContext();
      return;
    }
    clearTimeout(debounceId);
    debounceId = setTimeout(() => {
      try {
        if (disposed || !isExtensionAlive()) {
          cleanupDeadContext();
          return;
        }
        if (/(^|\.)youtube\.com$/i.test(window.location.hostname)) {
          injectYouTube();
        } else if (/(^|\.)bilibili\.com$/i.test(window.location.hostname)) {
          injectBilibili();
        }
      } catch {
        cleanupDeadContext();
      }
    }, 200);
  }

  // Receive toast notifications from right-click context menu
  if (isExtensionAlive()) {
    try {
      chrome.runtime.onMessage.addListener((msg) => {
        try {
          if (msg && msg.type === "VD_TOAST") {
            showSnackbar(msg.text || "", !msg.ok);
          }
        } catch {}
      });
    } catch {}
  }

  // Initial attach + staggered hydration retries (covers Next.js/Vue late hydration on Bangumi/YouTube)
  scheduleInject();
  setTimeout(scheduleInject, 600);
  setTimeout(scheduleInject, 1600);
  setTimeout(scheduleInject, 3200);

  window.addEventListener("yt-navigate-finish", scheduleInject);
  window.addEventListener("popstate", scheduleInject);
  window.addEventListener("resize", () => {
    if (disposed || !isExtensionAlive()) { cleanupDeadContext(); return; }
    try { applyThemeToElements(); } catch {}
  });

  // Catch SPA history.pushState / replaceState navigations on Bilibili & YouTube
  let lastHref = window.location.href;
  hrefTimer = setInterval(() => {
    if (disposed || !isExtensionAlive()) {
      cleanupDeadContext();
      return;
    }
    if (window.location.href !== lastHref) {
      lastHref = window.location.href;
      scheduleInject();
      setTimeout(scheduleInject, 800);
    }
  }, 700);

  const mqDark = window.matchMedia("(prefers-color-scheme: dark)");
  if (mqDark && mqDark.addEventListener) {
    mqDark.addEventListener("change", () => {
      if (disposed || !isExtensionAlive()) { cleanupDeadContext(); return; }
      try { applyThemeToElements(); } catch {}
    });
  }

  domObserver = new MutationObserver(() => {
    if (disposed || !isExtensionAlive()) {
      cleanupDeadContext();
      return;
    }
    try {
      const btn = document.getElementById(BTN_ID);
      if (!btn || !btn.isConnected || btn.offsetWidth === 0 || btn.offsetParent === null) {
        scheduleInject();
      } else if (
        btn.parentElement &&
        (btn.parentElement.classList.contains("video-toolbar-left") ||
          btn.parentElement.classList.contains("toolbar-left")) &&
        btn.parentElement.lastElementChild !== btn
      ) {
        scheduleInject();
      }
    } catch {
      cleanupDeadContext();
    }
  });
  domObserver.observe(document.documentElement, { childList: true, subtree: true });

  themeObserver = new MutationObserver(() => {
    if (disposed || !isExtensionAlive()) {
      cleanupDeadContext();
      return;
    }
    try { applyThemeToElements(); } catch {}
  });
  themeObserver.observe(document.documentElement, {
    attributes: true,
    attributeFilter: ["dark", "class", "style", "data-theme"]
  });
  if (document.body) {
    themeObserver.observe(document.body, {
      attributes: true,
      attributeFilter: ["dark", "class", "style", "data-theme"]
    });
  }
})();
