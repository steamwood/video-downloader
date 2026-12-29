#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Pure media metadata, format/range/checksum/apt/Bilibili parsers and formatters."""

import datetime
import hashlib
import json
import os
import platform
import re
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from vd_common import SITES, web_host
from vd_console import C


def is_remote_newer(remote_ver: str, local_ver: str) -> bool:
    if not remote_ver or not local_ver:
        return False
    r = remote_ver.strip().lstrip("vV")
    local = local_ver.strip().lstrip("vV")
    if r == local:
        return False
    rp = [int(x) for x in re.findall(r"\d+", r)]
    lp = [int(x) for x in re.findall(r"\d+", local)]
    if rp and lp:
        mx = max(len(rp), len(lp))
        rp += [0] * (mx - len(rp))
        lp += [0] * (mx - len(lp))
        return rp > lp
    return r != local


def check_interval_due(last_iso: str, days: int) -> bool:
    if not last_iso:
        return True
    try:
        dt = datetime.datetime.fromisoformat(last_iso.replace("Z", "+00:00"))
        now = datetime.datetime.now(datetime.timezone.utc)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        return (now - dt).total_seconds() >= days * 86400
    except Exception:
        return True


def format_size(num_bytes: Optional[float]) -> str:
    if not num_bytes or num_bytes <= 0:
        return "未知"
    if num_bytes >= 1024 ** 3:
        return f"{num_bytes / (1024 ** 3):.2f} GB"
    if num_bytes >= 1024 ** 2:
        return f"{num_bytes / (1024 ** 2):.1f} MB"
    if num_bytes >= 1024:
        return f"{num_bytes / 1024:.0f} KB"
    return f"{int(num_bytes)} B"


def format_duration(sec: float) -> str:
    sec = max(0, int(round(sec)))
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return f"{h:02d}:{m:02d}:{s:02d}" if h > 0 else f"{m:02d}:{s:02d}"


def extract_urls(text: str) -> Tuple[List[str], int, int]:
    if not text:
        return [], 0, 0
    raw_matches = re.findall(r'https?://(?:(?!https?://)[^\s"\'<>])+', text, re.I)
    seen = set()
    urls: List[str] = []
    dup = 0
    for m in raw_matches:
        u = m.rstrip(")]},.;。！，；")
        if not web_host(u):
            continue
        if u in seen:
            dup += 1
        else:
            seen.add(u)
            urls.append(u)
    return urls, len(urls) + dup, dup


def get_site_folder_name(site: str, url: str = "") -> str:
    if site in SITES:
        return site
    host = re.sub(r"^www\.", "", web_host(url))
    return re.sub(r"[^a-zA-Z0-9._-]+", "_", host)[:40].strip("_.") or "Other"


def is_youtube_radio_mix_url(url: str) -> bool:
    return bool(re.search(r"youtube\.com/watch\?(?:[^#]*&)?v=[A-Za-z0-9_-]+", url, re.I) and re.search(r"[?&]list=RD", url, re.I))


def read_downloaded_entries(record_file: Path, fallback_url: str = "") -> List[Tuple[str, str]]:
    if not record_file.exists():
        return []
    entries: List[Tuple[str, str]] = []
    for line in record_file.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        fp, su = line, fallback_url
        if line.startswith("["):
            try:
                fp, su = json.loads(line)
                if not isinstance(fp, str) or not isinstance(su, str):
                    continue
                if su in ("", "NA"):
                    su = fallback_url
            except (ValueError, TypeError):
                continue
        elif "@@URL@@" in line:
            fp_part, u_part = line.split("@@URL@@", 1)
            fp = fp_part.strip()
            if u_part.strip() and u_part.strip() != "NA":
                su = u_part.strip()
        if fp and os.path.isfile(fp):
            entries.append((fp, su))
    return entries


def parse_range_expression(expr: str, max_idx: int) -> List[int]:
    result = set()
    for part in re.split(r"[,，\s]+", expr.strip()):
        if not part:
            continue
        m = re.match(r"^(\d+)\s*[-~～]\s*(\d+)$", part)
        if m:
            a, b = int(m.group(1)), int(m.group(2))
            if a > b:
                a, b = b, a
            for k in range(max(1, a), min(max_idx, b) + 1):
                result.add(k)
        elif part.isdigit():
            k = int(part)
            if 1 <= k <= max_idx:
                result.add(k)
    return sorted(result)


def format_compact_index_spec(indices: List[int]) -> str:
    if not indices:
        return ""
    s = sorted(set(indices))
    parts = []
    start = prev = s[0]
    for cur in s[1:]:
        if cur == prev + 1:
            prev = cur
        else:
            parts.append(str(start) if start == prev else f"{start}-{prev}")
            start = prev = cur
    parts.append(str(start) if start == prev else f"{start}-{prev}")
    return ",".join(parts)


def parse_sha256sums(text: str) -> Dict[str, str]:
    sums: Dict[str, str] = {}
    for line in (text or "").splitlines():
        s = line.strip()
        if not s:
            continue
        m = re.match(r"^([0-9a-fA-F]{64})\s+\*?(\S+)$", s)
        if m:
            sums[m.group(2)] = m.group(1).lower()
    return sums


def verify_file_sha256(path: Path, expected_hex: str) -> bool:
    if not expected_hex or not re.fullmatch(r"[0-9a-fA-F]{64}", expected_hex):
        return False
    h = hashlib.sha256()
    try:
        with path.open("rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        return h.hexdigest().lower() == expected_hex.lower()
    except OSError:
        return False


def ytdlp_candidate_assets(machine: Optional[str] = None) -> List[str]:
    import platform

    arch = (machine or platform.machine()).lower()
    if arch in ("x86_64", "amd64"):
        return ["yt-dlp_linux", "yt-dlp"]
    if arch in ("aarch64", "arm64"):
        return ["yt-dlp_linux_aarch64", "yt-dlp"]
    return ["yt-dlp"]


def parse_apt_simulate_remove(output: str) -> List[str]:
    """Parse package names listed under 'The following packages will be REMOVED:' from `apt-get -s remove`."""
    removed: List[str] = []
    in_removed = False
    for raw_line in (output or "").splitlines():
        if re.match(r"^The following packages will be REMOVED:\s*$", raw_line.strip()):
            in_removed = True
            continue
        if in_removed:
            if not raw_line.startswith((" ", "\t")) or not raw_line.strip():
                in_removed = False
                continue
            for tok in raw_line.strip().split():
                pkg = tok.rstrip("*").split(":", 1)[0].strip()
                if pkg:
                    removed.append(pkg)
    return removed


def inspect_cookie_auth(path: Path, keys: List[str]) -> Tuple[bool, bool, str]:
    now = int(time.time())
    has_auth = False
    valid_auth = False
    min_exp = 10 ** 18
    try:
        for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
            clean = line[10:] if line.startswith("#HttpOnly_") else line
            if not clean.strip() or clean.startswith("#"):
                continue
            cols = clean.split("\t")
            if len(cols) >= 7 and cols[5] in keys:
                has_auth = True
                try:
                    exp = int(cols[4])
                except ValueError:
                    exp = 0
                if exp == 0 or exp > now:
                    valid_auth = True
                    if 0 < exp < min_exp:
                        min_exp = exp
    except OSError:
        pass
    exp_str = datetime.datetime.fromtimestamp(min_exp).strftime("%Y-%m-%d") if min_exp < 10 ** 18 else ""
    return has_auth, valid_auth, exp_str


def parse_bili_nav_json(raw: str, cookie_file: Path) -> Dict[str, Any]:
    leaf = cookie_file.name
    if raw:
        try:
            j = json.loads(raw)
            if j.get("code") == 0 and j.get("data", {}).get("isLogin"):
                data = j["data"]
                uname = str(data.get("uname", ""))
                is_vip = data.get("vipStatus") == 1
                vip_lbl = ("年度大会员 · 可下4K/高码率" if data.get("vipType") == 2 else "大会员 · 可下4K/高码率") if is_vip else "普通账号 · 最高1080P"
                return {"is_login": True, "summary": f"已登录 [{uname}] ({vip_lbl})  [{leaf}]", "color": C.GREEN, "short": f"已登录: {uname}"}
            return {"is_login": False, "summary": f"Cookie 已失效或未登录！({leaf}) — 请按 K 重新导入", "color": C.RED, "short": "Cookie已失效!"}
        except Exception:
            pass
    _, valid, exp = inspect_cookie_auth(cookie_file, ["SESSDATA"])
    if valid:
        return {"is_login": True, "summary": f"已加载 {leaf}（本地 SESSDATA 有效{f'至 {exp}' if exp else ''}）", "color": C.YELLOW, "short": leaf}
    return {"is_login": False, "summary": f"{leaf} 缺少有效 SESSDATA（请按 K 更新）", "color": C.RED, "short": "Cookie无效!"}


def parse_media_formats(info: Dict[str, Any]) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
    videos, audios = [], []
    dur = float(info.get("duration") or 0)
    for f in info.get("formats") or []:
        if not isinstance(f, dict) or f.get("format_id") is None:
            continue
        fid = str(f["format_id"])
        vc = str(f.get("vcodec") or "none").lower()
        ac = str(f.get("acodec") or "none").lower()
        proto = str(f.get("protocol") or "").lower()
        # Generic direct links commonly give null codecs. Explicit "none" means absent.
        if not f.get("vcodec") and f.get("video_ext") not in (None, "none", ""):
            vc = "unknown"
            if not f.get("acodec"):
                ac = "unknown"
        if not f.get("acodec") and f.get("audio_ext") not in (None, "none", ""):
            ac = "unknown"
        if vc == "none" and ac == "none":
            continue
        sz = f.get("filesize") or f.get("filesize_approx") or (dur * float(f.get("tbr") or 0) * 125.0 if dur else 0)
        is_hls = "m3u8" in proto
        if vc != "none":
            h = int(f.get("height") or 0)
            fps = int(round(float(f.get("fps") or 0)))
            fam = "H.264" if vc.startswith(("avc1", "h264")) else ("H.265" if vc.startswith(("hev1", "hvc1", "hevc")) else ("AV1" if vc.startswith(("av01", "av1")) else ("VP9" if vc.startswith("vp9") else vc[:8])))
            hls_tag = " [HLS分片·较慢]" if is_hls else ""
            resolution = f"{h}P" if h else "原始画质"
            videos.append({
                "id": fid,
                "height": h,
                "fps": fps,
                "tbr": int(round(float(f.get("tbr") or f.get("vbr") or 0))),
                "is_hls": is_hls,
                "has_audio": ac != "none",
                "codec": fam,
                "ext": f.get("ext", "mp4"),
                "size": format_size(sz),
                "label": f"{resolution} {f'{fps}fps ' if fps else ''}[{fam}] {format_size(sz)}{hls_tag} (ID:{fid})",
            })
        else:
            abr = int(round(float(f.get("abr") or f.get("tbr") or 0)))
            ac_short = "AAC" if ac.startswith("mp4a") else ("Opus" if "opus" in ac else ("FLAC" if "flac" in ac else ac[:8]))
            audios.append({
                "id": fid,
                "abr": abr,
                "codec": ac_short,
                "ext": f.get("ext", "m4a"),
                "size": format_size(sz),
                "label": f"{ac_short} {abr}k ({f.get('ext', '')}) {format_size(sz)} (ID:{fid})",
            })
    videos.sort(key=lambda x: (x["height"], 0 if x["is_hls"] else 1, x["fps"], x["tbr"]), reverse=True)
    audios.sort(key=lambda x: x["abr"], reverse=True)
    if not audios and videos and all(v["has_audio"] for v in videos):
        audios.append(dict(id=videos[0]["id"], embedded=True, label="保留视频内音轨（如有）"))
    return videos, audios


def parse_subtitle_tracks(info: Dict[str, Any]) -> List[Dict[str, str]]:
    tracks: List[Dict[str, str]] = []
    for key, src, tag in (("subtitles", "official", "官方/人工"), ("automatic_captions", "auto", "自动/机翻")):
        d = info.get(key) or {}
        for code, fmts in d.items():
            if code.lower() in ("danmaku", "live_chat"):
                continue
            exts = [str(x.get("ext", "")) for x in (fmts or []) if isinstance(x, dict)]
            if exts and all(e in ("xml", "live_chat") for e in exts):
                continue
            prio = 10 if code.lower().startswith(("zh-hans", "zh-cn", "ai-zh", "zh")) else (20 if code.lower().startswith(("en", "ai-en")) else (30 if code.lower().startswith(("ja", "ai-ja")) else 50))
            if src == "auto":
                prio += 100
            tracks.append({"code": code, "source": src, "prio": str(prio).zfill(3), "label": f"{code} [{tag}]"})
    tracks.sort(key=lambda x: (x["prio"], x["code"]))
    return tracks
