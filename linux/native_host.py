#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Video Downloader Companion — Chrome / Edge / Chromium Native Messaging Host (Linux)
Protocol: 4-byte Little-Endian uint32 length prefix + UTF-8 JSON on stdin/stdout.
Same video requests can focus the most recent window. Other jobs run independently.
"""

import fcntl
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import urllib.parse
import uuid
from pathlib import Path
from typing import Any, Dict, Optional

from vd_common import BIN_DIR, CONFIG_DIR, RUNTIME_DIR, detect_site, runtime_dir, web_host, write_private, ytdlp_runtime_info

APP_VERSION = "v1.7.0"
INSTANCE_FILE = RUNTIME_DIR / "vd_gui_instance.json"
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


def canonical_video_key(url: str) -> str:
    parts = urllib.parse.urlsplit(url)
    u = (parts.hostname or "") + parts.path + "?" + parts.query
    m_b = re.search(r"^(?:[a-z0-9-]+\.)*bilibili\.com/video/(BV[0-9A-Za-z]+|av\d+)", u, re.I)
    if m_b:
        m_p = re.search(r"[?&]p=(\d+)", u, re.I)
        return f"bili:{m_b.group(1)}:p{m_p.group(1) if m_p else '1'}"
    m_bg = re.search(r"^(?:[a-z0-9-]+\.)*bilibili\.com/bangumi/play/(ep\d+|ss\d+)", u, re.I)
    if m_bg:
        return f"bili:{m_bg.group(1).lower()}"
    m_yt = re.search(r"^(?:[a-z0-9-]+\.)*(?:youtube\.com/watch\?[^#]*[?&]v=|youtube\.com/watch\?v=|youtu\.be/|youtube\.com/shorts/)([A-Za-z0-9_-]{6,})", u, re.I)
    if m_yt:
        return f"yt:{m_yt.group(1)}"
    return f"{parts.scheme.lower()}://{parts.netloc.lower()}{parts.path.rstrip('/')}{('?' + parts.query) if parts.query else ''}"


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
        if not pid_alive(pid) or b"--gui-job" not in Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0"):
            return None
        return data
    except (OSError, ValueError, TypeError, OverflowError, AttributeError):
        return None


def focus_existing_window(pid: int) -> bool:
    if shutil.which("xdotool"):
        try:
            res = subprocess.run(["xdotool", "search", "--pid", str(pid)], capture_output=True, text=True, timeout=2)
            wids = [x.strip() for x in res.stdout.splitlines() if x.strip()]
            if wids:
                subprocess.run(["xdotool", "windowactivate", "--sync", wids[-1]], timeout=2, check=True, capture_output=True)
                return True
        except Exception:
            pass
    return False


def write_atomic_600(dest: Path, text: str) -> None:
    write_private(dest, text.encode("utf-8"))


def sync_cookies(site: str, has_login: bool, raw_netscape: str) -> Dict[str, Any]:
    res: Dict[str, Any] = {"synced": False, "syncedFile": "", "tempCookieFile": ""}
    if not raw_netscape.strip():
        return res

    if site == "Bilibili":
        if has_login and re.search(r"(?m)\tSESSDATA\t\S+", raw_netscape):
            write_atomic_600(CONFIG_DIR / "bilibili_cookies.txt", raw_netscape)
            res["synced"] = True
            res["syncedFile"] = "bilibili_cookies.txt"
    elif site == "YouTube":
        if has_login and re.search(r"(?m)\t(SAPISID|__Secure-3PAPISID|LOGIN_INFO|SID)\t\S+", raw_netscape):
            write_atomic_600(CONFIG_DIR / "youtube_cookies.txt", raw_netscape)
            res["synced"] = True
            res["syncedFile"] = "youtube_cookies.txt"
    else:
        tmp_ck = runtime_dir() / f"vd_cookie_{uuid.uuid4().hex[:12]}.txt"
        write_atomic_600(tmp_ck, raw_netscape)
        res["synced"] = True
        res["syncedFile"] = "session"
        res["tempCookieFile"] = str(tmp_ck)
    return res


def launch_minimal_gui(job_path: Path) -> int:
    if LAUNCHER_BIN.exists() and FALLBACK_SCRIPT.parent == Path('/usr/share/video-downloader'):
        cmd = [str(LAUNCHER_BIN), "--gui-job", str(job_path)]
    else:
        cmd = [sys.executable, str(FALLBACK_SCRIPT), "--gui-job", str(job_path)]
    child_env = os.environ.copy()
    child_env["PATH"] = f"{BIN_DIR}{os.pathsep}{child_env.get('PATH', '')}"
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        env=child_env,
        start_new_session=True,
    )
    return proc.pid


def gui_ready() -> bool:
    if not os.environ.get("DISPLAY"):
        return False
    try:
        import tkinter
        return bool(tkinter.Tk) and FALLBACK_SCRIPT.is_file()
    except ImportError:
        return False


def handle_download(msg: Dict[str, Any]) -> Dict[str, Any]:
    url = msg.get("url")
    if not web_host(url):
        return {"ok": False, "error": "无效的网页链接"}
    if not gui_ready():
        return {"ok": False, "error": "需要图形桌面与 python3-tk，请使用终端下载或检查 DISPLAY。"}
    mode = msg.get("mode")
    if mode not in ("window", "best_mp4", "best_1080", "video_only", "audio_mp3"):
        mode = "window"
    theme = msg.get("theme")
    if theme not in ("dark", "light", "system"):
        theme = "system"
    site = detect_site(url)
    ckey = canonical_video_key(url)
    folder = runtime_dir()
    # Browser launches can arrive in separate host processes at the same time.
    with (folder / "host.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        existing = read_existing_instance()
        cookies = msg.get("cookiesNetscape")
        ck = sync_cookies(site, msg.get("hasLoginCookie") is True, cookies if isinstance(cookies, str) else "")
        job_path = folder / f"vd_gui_job_{uuid.uuid4().hex}.json"
        launched = False
        try:
            result = {"ok": True, "version": APP_VERSION, "site": site,
                      "cookieSynced": ck["synced"], "syncedFile": ck["syncedFile"]}
            if existing and existing.get("canonicalKey") == ckey and mode == "window":
                pid = int(existing["pid"])
                return dict(result, actionTaken="focused", pid=pid, focused=focus_existing_window(pid))
            job = dict(result, url=url, canonicalKey=ckey, title=str(msg.get("title") or ""),
                       mode=mode, theme=theme, tempCookieFile=ck["tempCookieFile"])
            write_atomic_600(job_path, json.dumps(job, ensure_ascii=False))
            pid = launch_minimal_gui(job_path)
            launched = True
            try:
                write_atomic_600(INSTANCE_FILE, json.dumps({"pid": pid, "canonicalKey": ckey}))
            except OSError:
                pass  # A failed focus hint must not cause a second launch.
            return dict(result, actionTaken="launched", pid=pid)
        finally:
            if not launched:
                job_path.unlink(missing_ok=True)
                if ck["tempCookieFile"]:
                    Path(ck["tempCookieFile"]).unlink(missing_ok=True)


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

        if not isinstance(msg, dict):
            send_message({"ok": False, "error": "Expected JSON object"})
            continue
        action = msg.get("action")
        if action == "ping":
            yt_info = ytdlp_runtime_info()
            send_message({
                "ok": True,
                "version": APP_VERSION,
                "host": "linux",
                "guiReady": gui_ready(),
                "ytdlpPath": yt_info["active_path"],
                "ytdlpManaged": yt_info["is_managed"],
            })
            continue

        if action == "download":
            try:
                send_message(handle_download(msg))
            except (OSError, ValueError, TypeError):
                send_message({"ok": False, "error": "任务创建失败，请检查安装路径和目录权限。"})
            continue

        send_message({"ok": False, "error": "Unsupported action"})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
