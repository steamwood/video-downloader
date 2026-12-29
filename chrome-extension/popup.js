// Video Downloader Companion — Material 3 Popup Controller

let currentTab = null;

function setStatus(text, kind = "ok") {
  const el = document.getElementById("statusMsg");
  el.textContent = text;
  el.className = `status-msg${kind === "ok" ? "" : " " + kind}`;
}

function setButtonsEnabled(enabled) {
  for (const id of ["btnWindow", "btnBest", "btnVidOnly", "btnAudio"]) {
    document.getElementById(id).disabled = !enabled;
  }
}

function queryActiveTab() {
  return new Promise((resolve) => {
    try {
      chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
        void chrome.runtime.lastError;
        resolve(tabs && tabs[0] ? tabs[0] : null);
      });
    } catch {
      resolve(null);
    }
  });
}

async function init() {
  currentTab = await queryActiveTab();
  const url = (currentTab && currentTab.url) || "";
  const title = (currentTab && currentTab.title) || "当前标签页";
  const isHttp = /^https?:\/\//i.test(url);

  document.getElementById("pageTitle").textContent = isHttp ? title : "当前页面不支持";
  document.getElementById("pageUrl").textContent = isHttp ? url : "请打开视频网页";
  setButtonsEnabled(isHttp);

  const siteChip = document.getElementById("siteChip");
  const cookieSep = document.getElementById("cookieSep");
  const cookieChip = document.getElementById("cookieChip");

  if (isHttp) {
    cookieSep.classList.remove("hidden");
    cookieChip.classList.remove("hidden");
    cookieChip.textContent = "检测 Cookie 中...";
    chrome.runtime.sendMessage({ type: "VD_CHECK_COOKIES", url, storeId: currentTab && currentTab.cookieStoreId }, (ck) => {
      if (chrome.runtime.lastError || !ck) {
        cookieChip.textContent = "Cookie 检测未完成";
        return;
      }
      siteChip.textContent = ck.site === "Other" ? "网页" : ck.site;
      const st = ck.cookieStatus || (ck.hasLoginCookie ? "auth_cookie" : (ck.cookieCount > 0 ? "site_cookie" : "none"));
      if (st === "auth_cookie") {
        cookieChip.textContent = "检测到登录凭证（未验活）";
      } else if (st === "site_cookie") {
        cookieChip.textContent = "含普通网页 Cookie（未确认登录）";
      } else {
        cookieChip.textContent = (ck.site === "Bilibili" || ck.site === "YouTube") ? "未检测到登录凭证" : "无网页 Cookie";
      }
    });
  } else {
    siteChip.textContent = "非网页";
    cookieSep.classList.add("hidden");
    cookieChip.classList.add("hidden");
  }

  chrome.runtime.sendMessage({ type: "VD_PING" }, (res) => {
    const lastErr = chrome.runtime.lastError;
    const pill = document.getElementById("connPill");
    if (!lastErr && res && res.ok) {
      pill.textContent = `宿主已连接 ${res.version || ""}`.trim();
      pill.className = "conn-text";
    } else {
      pill.textContent = "未连接";
      pill.className = "conn-text conn-warn";
      setStatus("请先打开下载器，按 B 关联浏览器。", "warn");
    }
  });

  const bind = (id, mode) => {
    document.getElementById(id).addEventListener("click", () => {
      if (!currentTab || !currentTab.url) return;
      setButtonsEnabled(false);
      setStatus("正在打开...", "ok");
      const theme = window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
      chrome.runtime.sendMessage(
        { type: "VD_LAUNCH", url: currentTab.url, title: currentTab.title || "", mode, theme, storeId: currentTab.cookieStoreId },
        (res) => {
          const lastErr = chrome.runtime.lastError;
          if (!lastErr && res && res.ok) {
            let msg = "已打开";
            if (res.actionTaken === "focused") msg = "窗口已置顶";
            else if (res.actionTaken === "queued") msg = "已加入队列";
            else if (res.actionTaken === "replaced") msg = "已切换视频";
            setStatus(msg, "ok");
            setTimeout(() => window.close(), 450);
          } else {
            setButtonsEnabled(true);
            if (res && res.notRegistered) {
              setStatus("请先打开下载器，按 B 关联浏览器。", "warn");
            } else {
              setStatus(`打开失败：${(res && res.error) || "未知错误"}`, "err");
            }
          }
        }
      );
    });
  };

  bind("btnWindow", "window");
  bind("btnBest", "best_mp4");
  bind("btnVidOnly", "video_only");
  bind("btnAudio", "audio_mp3");
}

init();
