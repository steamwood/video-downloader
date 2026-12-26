#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Video Downloader Companion — Chrome / Edge / Chromium Native Messaging Host (Linux)
Protocol: 4-byte Little-Endian uint32 length prefix + UTF-8 JSON on stdin/stdout.
Single-instance policy:
  - Same video URL -> raise existing window via wmctrl/xdotool
  - Different URL  -> cleanly close existing window, then launch new one
"""

import json
import os
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid
from pathlib import Path
from typing import Any, Dict, Optional

APP_VERSION = "v1.6.0"
CONFIG_DIR = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "video-downloader"
INSTANCE_FILE = Path(tempfile.gettempdir()) / "vd_gui_instance.json"
LAUNCHER_BIN = Path("/usr/bin/video-downloader")
FALLBACK_SCRIPT = Path(__file__).resolve().parent / "video_downloader.py"


def read_exact(stream, n: int) -> Optional[bytes]:
    chunks = []
    remaining = n
    while remaining > 0:
        data = stream.read(remaining)
        if not data:
            return None
        chunks.append(data)
        remaining -= len(data)
    return b"".join(chunks)


def send_message(obj: Dict[str, Any]) -> None:
    payload = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    sys.stdout.buffer.write(struct.pack("<I", len(payload)))
    sys.stdout.buffer.write(payload)
    sys.stdout.buffer.flush()


def detect_site(url: str) -> str:
    low = url.lower()
    if any(k in low for k in ("bilibili.com", "b23.tv", "bili2233.cn")):
        return "Bilibili"
    if any(k in low for k in ("youtube.com", "youtu.be")):
        return "YouTube"
    if any(k in low for k in ("douyin.com", "iesdouyin.com")):
        return "Douyin"
    if any(k in low for k in ("twitter.com", "x.com")):
        return "X/Twitter"
    return "通用站点"


def canonical_video_key(url: str) -> str:
    u = url.strip()
    m_b = re.search(r"bilibili\.com/video/(BV[0-9A-Za-z]+|av\d+)", u, re.I)
    if m_b:
        m_p = re.search(r"[?&]p=(\d+)", u, re.I)
        return f"bili:{m_b.group(1)}:p{m_p.group(1) if m_p else '1'}"
    m_bg = re.search(r"bilibili\.com/bangumi/play/(ep\d+|ss\d+)", u, re.I)
    if m_bg:
        return f"bili:{m_bg.group(1).lower()}"
    m_yt = re.search(r"(?:youtube\.com/watch\?[^#]*[?&]v=|youtube\.com/watch\?v=|youtu\.be/|youtube\.com/shorts/)([A-Za-z0-9_-]{6,})", u, re.I)
    if m_yt:
        return f"yt:{m_yt.group(1)}"
    try:
        pr = urllib.parse.urlsplit(u)
        return f"{pr.scheme.lower()}://{pr.netloc.lower()}{pr.path.rstrip('/')}{('?' + pr.query) if pr.query else ''}"
    except Exception:
        return u.split("#")[0].rstrip("/")


def pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def read_existing_instance() -> Optional[Dict[str, Any]]:
    if not INSTANCE_FILE.exists():
        return None
    try:
        data = json.loads(INSTANCE_FILE.read_text(encoding="utf-8"))
        pid = int(data.get("pid") or 0)
        if not pid_alive(pid):
            return None
        return data
    except Exception:
        return None


def focus_existing_window(pid: int) -> bool:
    if shutil.which("xdotool"):
        try:
            res = subprocess.run(["xdotool", "search", "--pid", str(pid)], capture_output=True, text=True, timeout=2)
            wids = [x.strip() for x in res.stdout.splitlines() if x.strip()]
            if wids:
                subprocess.run(["xdotool", "windowactivate", "--sync", wids[-1]], timeout=2, check=False)
                return True
        except Exception:
            pass
    if shutil.which("wmctrl"):
        try:
            subprocess.run(["wmctrl", "-a", "视频下载器"], timeout=2, check=False)
            return True
        except Exception:
            pass
    return False


def close_existing_instance(inst: Dict[str, Any]) -> None:
    pid = int(inst.get("pid") or 0)
    if pid > 0:
        try:
            os.killpg(os.getpgid(pid), signal.SIGTERM)
        except Exception:
            try:
                os.kill(pid, signal.SIGTERM)
            except Exception:
                pass
        for _ in range(15):
            if not pid_alive(pid):
                break
            time.sleep(0.1)
        if pid_alive(pid):
            try:
                os.killpg(os.getpgid(pid), signal.SIGKILL)
            except Exception:
                pass
    INSTANCE_FILE.unlink(missing_ok=True)


def write_atomic_600(dest: Path, text: str) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.parent / f".tmp_ck_{os.getpid()}_{uuid.uuid4().hex[:8]}"
    tmp.write_text(text, encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, dest)


def sync_cookies(site: str, has_login: bool, raw_netscape: str) -> Dict[str, Any]:
    res: Dict[str, Any] = {"synced": False, "syncedFile": "", "tempCookieFile": ""}
    if not has_login or not raw_netscape.strip():
        return res

    if site == "Bilibili":
        if re.search(r"(?m)\tSESSDATA\t\S+", raw_netscape):
            write_atomic_600(CONFIG_DIR / "bilibili_cookies.txt", raw_netscape)
            res["synced"] = True
            res["syncedFile"] = "bilibili_cookies.txt"
    elif site == "YouTube":
        if re.search(r"(?m)\t(SAPISID|__Secure-3PAPISID|LOGIN_INFO|SID)\t\S+", raw_netscape):
            write_atomic_600(CONFIG_DIR / "youtube_cookies.txt", raw_netscape)
            res["synced"] = True
            res["syncedFile"] = "youtube_cookies.txt"
    else:
        tmp_ck = Path(tempfile.gettempdir()) / f"vd_cookie_{uuid.uuid4().hex[:12]}.txt"
        tmp_ck.write_text(raw_netscape, encoding="utf-8")
        os.chmod(tmp_ck, 0o600)
        res["synced"] = True
        res["syncedFile"] = "session"
        res["tempCookieFile"] = str(tmp_ck)
    return res


def launch_minimal_gui(job_path: Path) -> int:
    if LAUNCHER_BIN.exists():
        cmd = [str(LAUNCHER_BIN), "--gui-job", str(job_path)]
    else:
        cmd = [sys.executable, str(FALLBACK_SCRIPT), "--gui-job", str(job_path)]
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    return proc.pid


def main() -> int:
    stdin = sys.stdin.buffer
    while True:
        hdr = read_exact(stdin, 4)
        if hdr is None:
            break
        msg_len = struct.unpack("<I", hdr)[0]
        if msg_len == 0 or msg_len > 8 * 1024 * 1024:
            send_message({"ok": False, "error": f"Invalid length: {msg_len}"})
            break
        raw = read_exact(stdin, msg_len)
        if raw is None:
            break
        try:
            msg = json.loads(raw.decode("utf-8"))
        except Exception:
            send_message({"ok": False, "error": "Malformed JSON"})
            continue

        action = str(msg.get("action") or "")
        if action == "ping":
            send_message({"ok": True, "version": APP_VERSION, "host": "linux", "guiReady": True})
            continue

        if action == "download":
            url = str(msg.get("url") or "").strip()
            if not re.match(r"^https?://\S+", url, re.I):
                send_message({"ok": False, "error": "无效的网页链接"})
                continue

            mode = str(msg.get("mode") or "window")
            if mode not in ("window", "best_mp4", "best_1080", "video_only", "audio_mp3"):
                mode = "window"
            theme = str(msg.get("theme") or "system")
            if theme not in ("dark", "light", "system"):
                theme = "system"

            raw_site = str(msg.get("site") or "")
            site = ("X/Twitter" if raw_site == "X_Twitter" else raw_site) if raw_site and raw_site != "Other" else detect_site(url)
            ck_res = sync_cookies(site, bool(msg.get("hasLoginCookie")), str(msg.get("cookiesNetscape") or ""))
            ckey = canonical_video_key(url)

            existing = read_existing_instance()
            replaced = False
            if existing:
                if existing.get("canonicalKey") == ckey:
                    focused = focus_existing_window(int(existing["pid"]))
                    if ck_res["tempCookieFile"]:
                        Path(ck_res["tempCookieFile"]).unlink(missing_ok=True)
                    send_message({
                        "ok": True,
                        "version": APP_VERSION,
                        "site": site,
                        "cookieSynced": ck_res["synced"],
                        "syncedFile": ck_res["syncedFile"],
                        "actionTaken": "focused",
                        "focused": focused,
                        "pid": int(existing["pid"]),
                    })
                    continue
                close_existing_instance(existing)
                replaced = True

            job_path = Path(tempfile.gettempdir()) / f"vd_gui_job_{uuid.uuid4().hex[:12]}.json"
            job_payload = {
                "url": url,
                "canonicalKey": ckey,
                "title": str(msg.get("title") or ""),
                "mode": mode,
                "theme": theme,
                "site": site,
                "cookieSynced": ck_res["synced"],
                "syncedFile": ck_res["syncedFile"],
                "tempCookieFile": ck_res["tempCookieFile"],
            }
            job_path.write_text(json.dumps(job_payload, ensure_ascii=False), encoding="utf-8")
            os.chmod(job_path, 0o600)

            pid = launch_minimal_gui(job_path)
            INSTANCE_FILE.write_text(json.dumps({"pid": pid, "url": url, "canonicalKey": ckey}), encoding="utf-8")
            send_message({
                "ok": True,
                "version": APP_VERSION,
                "site": site,
                "cookieSynced": ck_res["synced"],
                "syncedFile": ck_res["syncedFile"],
                "actionTaken": "replaced" if replaced else "launched",
                "pid": pid,
            })
            continue

        send_message({"ok": False, "error": f"Unsupported action: {action}"})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
