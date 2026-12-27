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

  document.getElementById("pageTitle").textContent = isHttp ? title : "当前不是网页视频标签页";
  document.getElementById("pageUrl").textContent = isHttp ? url : "请切换到 B 站 / YouTube 或任意视频页";
  setButtonsEnabled(isHttp);

  if (isHttp) {
    chrome.runtime.sendMessage({ type: "VD_CHECK_COOKIES", url, storeId: currentTab && currentTab.cookieStoreId }, (ck) => {
      if (chrome.runtime.lastError || !ck) return;
      document.getElementById("siteChip").textContent = ck.site === "Other" ? "全站视频" : ck.site;
      const chip = document.getElementById("cookieChip");
      if (ck.hasLoginCookie) {
        chip.textContent = "已检测到登录态 · 自动同步";
        chip.className = "chip chip-ok";
      } else {
        chip.textContent = "未登录（免登录模式）";
        chip.className = "chip chip-muted";
      }
    });
  }

  chrome.runtime.sendMessage({ type: "VD_PING" }, (res) => {
    const lastErr = chrome.runtime.lastError;
    const pill = document.getElementById("connPill");
    if (!lastErr && res && res.ok) {
      pill.textContent = `已连接 ${res.version || ""}`.trim();
      pill.className = "pill pill-ok";
    } else {
      pill.textContent = "未关联本机";
      pill.className = "pill pill-warn";
      setStatus("首次使用请打开本地视频下载器，在主界面按 [B] 一键关联 Chrome / Edge。", "warn");
    }
  });

  const bind = (id, mode) => {
    document.getElementById(id).addEventListener("click", () => {
      if (!currentTab || !currentTab.url) return;
      setButtonsEnabled(false);
      setStatus("正在唤起极简下载窗口...", "ok");
      const theme = window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
      chrome.runtime.sendMessage(
        { type: "VD_LAUNCH", url: currentTab.url, title: currentTab.title || "", mode, theme, storeId: currentTab.cookieStoreId },
        (res) => {
          const lastErr = chrome.runtime.lastError;
          if (!lastErr && res && res.ok) {
            let msg = res.cookieSynced ? "已唤起窗口并同步登录态 Cookie ✓" : "已唤起下载窗口 ✓";
            if (res.actionTaken === "focused") msg = "该视频窗口已打开，已为您置顶 ✓";
            else if (res.actionTaken === "queued") msg = res.cookieSynced ? "原任务继续运行 · 已加入当前窗口并同步 Cookie ✓" : "原任务继续运行 · 已加入当前窗口 ✓";
            else if (res.actionTaken === "replaced") msg = res.cookieSynced ? "已切换至当前视频并同步 Cookie ✓" : "已切换至当前视频 ✓";
            setStatus(msg, "ok");
            setTimeout(() => window.close(), 550);
          } else {
            setButtonsEnabled(true);
            if (res && res.notRegistered) {
              setStatus("尚未关联本地程序：请打开视频下载器按 [B] 一键完成浏览器关联。", "warn");
            } else {
              setStatus(`唤起失败：${(res && res.error) || "未知错误"}`, "err");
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
