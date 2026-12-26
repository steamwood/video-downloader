// Video Downloader Companion — Manifest V3 Background Service Worker
// Handles Native Messaging, real-time current-site Cookie export, and Context Menus.

const HOST_NAME = "com.steamwood.videodownloader";

function detectSite(url) {
  const u = (url || "").toLowerCase();
  if (u.includes("bilibili.com") || u.includes("b23.tv") || u.includes("bili2233.cn")) return "Bilibili";
  if (u.includes("youtube.com") || u.includes("youtu.be")) return "YouTube";
  if (u.includes("douyin.com") || u.includes("iesdouyin.com")) return "Douyin";
  if (u.includes("twitter.com") || u.includes("x.com")) return "X_Twitter";
  if (u.includes("tiktok.com")) return "TikTok";
  if (u.includes("vimeo.com")) return "Vimeo";
  if (u.includes("nicovideo.jp")) return "Niconico";
  return "Other";
}

function cookiesToNetscape(cookies) {
  const lines = [
    "# Netscape HTTP Cookie File",
    "# Exported by Video Downloader Companion Extension",
    ""
  ];
  const seen = new Set();
  for (const c of cookies) {
    if (!c || !c.domain || !c.name) continue;
    const key = `${c.domain}|${c.path || "/"}|${c.name}`;
    if (seen.has(key)) continue;
    seen.add(key);
    const domain = c.domain.startsWith(".") ? c.domain : (c.hostOnly ? c.domain : `.${c.domain}`);
    const prefix = c.httpOnly ? "#HttpOnly_" : "";
    const includeSub = domain.startsWith(".") ? "TRUE" : "FALSE";
    const path = c.path || "/";
    const secure = c.secure ? "TRUE" : "FALSE";
    const expiry = c.expirationDate ? Math.floor(c.expirationDate) : 0;
    lines.push(`${prefix}${domain}\t${includeSub}\t${path}\t${secure}\t${expiry}\t${c.name}\t${c.value}`);
  }
  return lines.join("\n") + "\n";
}

function getCookiesCompat(query) {
  return new Promise((resolve) => {
    try {
      chrome.cookies.getAll(query, (list) => {
        void chrome.runtime.lastError;
        resolve(Array.isArray(list) ? list : []);
      });
    } catch {
      resolve([]);
    }
  });
}

async function collectSiteCookies(url, site) {
  try {
    let cookies = [];
    if (site === "Bilibili") {
      cookies = await getCookiesCompat({ domain: "bilibili.com" });
    } else if (site === "YouTube") {
      const [yt, gg] = await Promise.all([
        getCookiesCompat({ domain: "youtube.com" }),
        getCookiesCompat({ domain: "google.com" })
      ]);
      cookies = [...yt, ...gg];
    } else {
      cookies = await getCookiesCompat({ url });
    }

    const nowSec = Date.now() / 1000;
    const validCookies = cookies.filter((c) => !c.expirationDate || c.expirationDate > nowSec);

    let hasLoginCookie = false;
    if (site === "Bilibili") {
      hasLoginCookie = validCookies.some((c) => c.name === "SESSDATA" && c.value);
    } else if (site === "YouTube") {
      const authNames = new Set(["SAPISID", "__Secure-3PAPISID", "LOGIN_INFO", "SID"]);
      hasLoginCookie = validCookies.some((c) => authNames.has(c.name) && c.value);
    } else {
      hasLoginCookie = validCookies.length > 0;
    }

    return {
      hasLoginCookie,
      cookieCount: validCookies.length,
      cookiesNetscape: validCookies.length > 0 ? cookiesToNetscape(validCookies) : ""
    };
  } catch (err) {
    return { hasLoginCookie: false, cookieCount: 0, cookiesNetscape: "" };
  }
}

function sendNative(payload) {
  return new Promise((resolve) => {
    try {
      chrome.runtime.sendNativeMessage(HOST_NAME, payload, (response) => {
        const lastErr = chrome.runtime.lastError;
        if (lastErr) {
          resolve({
            ok: false,
            error: lastErr.message || "无法连接到本地下载器宿主",
            notRegistered: /not found|not installed|specified native messaging host/i.test(lastErr.message || "")
          });
          return;
        }
        resolve(response || { ok: true });
      });
    } catch (e) {
      resolve({ ok: false, error: String(e), notRegistered: true });
    }
  });
}

async function launchDownload(url, title, mode = "window", theme = "system") {
  if (!url || !/^https?:\/\//i.test(url)) {
    return { ok: false, error: "当前页面不是可下载的网页链接" };
  }
  const site = detectSite(url);
  const ck = await collectSiteCookies(url, site);
  const safeTheme = theme === "dark" || theme === "light" ? theme : "system";
  const res = await sendNative({
    action: "download",
    url,
    title: title || "",
    mode,
    theme: safeTheme,
    site,
    hasLoginCookie: ck.hasLoginCookie,
    cookiesNetscape: ck.hasLoginCookie ? ck.cookiesNetscape : ""
  });
  return {
    ...res,
    site,
    hasLoginCookie: ck.hasLoginCookie
  };
}

// ---- Context Menus ----
function registerContextMenus() {
  const ignoreErr = () => { void chrome.runtime.lastError; };
  chrome.contextMenus.removeAll(() => {
    void chrome.runtime.lastError;
    chrome.contextMenus.create({
      id: "vd-root",
      title: "视频下载器",
      contexts: ["page", "link", "video"]
    }, ignoreErr);
    chrome.contextMenus.create({
      id: "vd-window",
      parentId: "vd-root",
      title: "打开极简下载窗口（选画质 / 多P / 双语字幕）",
      contexts: ["page", "link", "video"]
    }, ignoreErr);
    chrome.contextMenus.create({
      id: "vd-best",
      parentId: "vd-root",
      title: "极速下载：最佳画质 MP4",
      contexts: ["page", "link", "video"]
    }, ignoreErr);
    chrome.contextMenus.create({
      id: "vd-video-only",
      parentId: "vd-root",
      title: "仅下载纯视频（无音频）",
      contexts: ["page", "link", "video"]
    }, ignoreErr);
    chrome.contextMenus.create({
      id: "vd-audio-mp3",
      parentId: "vd-root",
      title: "仅提取音频（MP3 最高音质）",
      contexts: ["page", "link", "video"]
    }, ignoreErr);
  });
}

chrome.runtime.onInstalled.addListener(registerContextMenus);
chrome.runtime.onStartup.addListener(registerContextMenus);

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const targetUrl = info.linkUrl || info.pageUrl || (tab && tab.url) || "";
  const title = (tab && tab.title) || "";
  const modeMap = {
    "vd-window": "window",
    "vd-best": "best_mp4",
    "vd-video-only": "video_only",
    "vd-audio-mp3": "audio_mp3"
  };
  const mode = modeMap[info.menuItemId];
  if (!mode) return;

  const res = await launchDownload(targetUrl, title, mode, "system");
  if (tab && tab.id) {
    let okText = res.cookieSynced ? "已唤起视频下载器 · 已同步登录态 Cookie" : "已唤起视频下载器";
    if (res.actionTaken === "focused") {
      okText = "该视频已在下载窗口中，已为您置顶";
    } else if (res.actionTaken === "queued") {
      okText = res.cookieSynced ? "原任务继续后台运行 · 已载入新视频并同步 Cookie" : "原任务继续后台运行 · 已将新视频载入当前窗口";
    } else if (res.actionTaken === "replaced") {
      okText = res.cookieSynced ? "已切换至当前视频 · 已同步登录态 Cookie" : "已切换至当前视频";
    }
    try {
      chrome.tabs.sendMessage(
        tab.id,
        {
          type: "VD_TOAST",
          ok: !!res.ok,
          text: res.ok
            ? okText
            : (res.notRegistered ? "请先在本地启动器按 [B] 一键关联浏览器" : `唤起失败：${res.error || "未知错误"}`)
        },
        () => { void chrome.runtime.lastError; }
      );
    } catch {}
  }
});

// ---- Message Router (from Popup & Content Script) ----
chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || !msg.type) return;

  if (msg.type === "VD_PING") {
    sendNative({ action: "ping" }).then(sendResponse);
    return true;
  }

  if (msg.type === "VD_CHECK_COOKIES") {
    const site = detectSite(msg.url);
    collectSiteCookies(msg.url, site).then((ck) => {
      sendResponse({ site, hasLoginCookie: ck.hasLoginCookie, cookieCount: ck.cookieCount });
    });
    return true;
  }

  if (msg.type === "VD_LAUNCH") {
    const url = msg.url || (sender.tab && sender.tab.url) || "";
    const title = msg.title || (sender.tab && sender.tab.title) || "";
    launchDownload(url, title, msg.mode || "window", msg.theme || "system").then(sendResponse);
    return true;
  }
});
