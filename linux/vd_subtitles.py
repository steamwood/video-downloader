#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Unified sweep-line zero-overlap bilingual ASS subtitle parser and builder."""

import os
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any, List, Optional, Tuple


def _run_capture(cmd: List[str], timeout: int = 8) -> Tuple[int, str]:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, errors="replace")
        return r.returncode, (r.stdout or "").strip()
    except Exception:
        return -1, ""


def srt_time_to_ms(t: str) -> int:
    m = re.match(r"(\d+):(\d{2}):(\d{2})[,.](\d{1,3})", t.strip())
    if not m:
        return 0
    h, mn, s, ms = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4).ljust(3, "0")[:3])
    return ((h * 3600 + mn * 60 + s) * 1000) + ms


def format_ass_time(ms: int) -> str:
    ms = max(0, ms)
    cs = (ms // 10) % 100
    tot_s = ms // 1000
    h, rem = divmod(tot_s, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}.{cs:02d}"


def parse_srt_file(srt_path: str) -> List[Tuple[int, int, List[str]]]:
    raw = Path(srt_path).read_text(encoding="utf-8", errors="replace").lstrip("\ufeff")
    raw = raw.replace("\r\n", "\n").replace("\r", "\n")
    raw_cues: List[Tuple[int, int, List[str]]] = []
    for blk in re.split(r"\n\n+", raw):
        lines = [ln.strip() for ln in blk.split("\n") if ln.strip()]
        if len(lines) < 2:
            continue
        t_idx = -1
        m_time = None
        for i in range(min(2, len(lines))):
            m = re.search(r"(\d+:\d{2}:\d{2}[,.]\d{1,3})\s*-->\s*(\d+:\d{2}:\d{2}[,.]\d{1,3})", lines[i])
            if m:
                t_idx = i
                m_time = m
                break
        if t_idx < 0 or m_time is None or t_idx + 1 >= len(lines):
            continue
        s_ms, e_ms = srt_time_to_ms(m_time.group(1)), srt_time_to_ms(m_time.group(2))
        if e_ms <= s_ms:
            continue
        t_lines = []
        for ln in lines[t_idx + 1 :]:
            c = re.sub(r"<[^>]+>", "", ln)
            for k, v in (("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", '"'), ("&#39;", "'"), ("&nbsp;", " ")):
                c = c.replace(k, v)
            c = c.strip()
            if c:
                t_lines.append(c)
        if t_lines:
            raw_cues.append((s_ms, e_ms, t_lines))

    # Deduplicate rolling YouTube captions & intra-track overlaps
    cleaned: List[List[Any]] = []
    for s_ms, e_ms, t_lines in sorted(raw_cues, key=lambda x: (x[0], x[1])):
        cur = list(t_lines)
        if cleaned:
            ps, pe, pl = cleaned[-1]
            if "\n".join(cur) == "\n".join(pl) and (s_ms - pe) <= 150:
                cleaned[-1][1] = max(pe, e_ms)
                continue
            if (e_ms - s_ms) < 45 and len(cur) == 1 and cur[0] in pl:
                continue
            if len(cur) >= 2 and pl and cur[0] == pl[-1] and (s_ms - pe) <= 180:
                cur.pop(0)
            if not cur:
                continue
            if s_ms < pe:
                if (s_ms - ps) >= 40:
                    cleaned[-1][1] = s_ms
                    if (cleaned[-1][1] - cleaned[-1][0]) < 40:
                        cleaned.pop()
                else:
                    for ln in cur:
                        if ln not in pl:
                            pl.append(ln)
                    cleaned[-1][1] = max(pe, e_ms)
                    continue
        cleaned.append([s_ms, e_ms, cur])
    return [(int(x[0]), int(x[1]), list(x[2])) for x in cleaned]


def detect_linux_cjk_font() -> str:
    if shutil.which("fc-list"):
        rc, out = _run_capture(["fc-list", ":lang=zh", "family"], 4)
        if rc == 0 and out:
            fams = [x.split(",")[0].strip() for x in out.splitlines() if x.strip()]
            for pref in ("Noto Sans CJK SC", "Source Han Sans SC", "WenQuanYi Micro Hei", "Microsoft YaHei", "PingFang SC", "Droid Sans Fallback"):
                for f in fams:
                    if pref.lower() in f.lower():
                        return f
            if fams:
                return fams[0]
    return "Noto Sans CJK SC"


def build_merged_ass(primary_srt: str, secondary_srt: Optional[str], out_ass: str, video_w: int, video_h: int, font_scale: float = 1.0) -> None:
    if video_h > video_w:
        play_x, play_y = 1080, round(1080.0 * video_h / max(1, video_w))
        pri_sz, sec_sz, margin_lr, margin_v = round(50 * font_scale), round(36 * font_scale), 54, 88
    else:
        play_y, play_x = 1080, round(1080.0 * video_w / max(1, video_h))
        pri_sz, sec_sz, margin_lr, margin_v = round(54 * font_scale), round(38 * font_scale), 48, 34

    font = detect_linux_cjk_font()
    header = [
        "[Script Info]",
        "ScriptType: v4.00+",
        f"PlayResX: {play_x}",
        f"PlayResY: {play_y}",
        "WrapStyle: 0",
        "ScaledBorderAndShadow: yes",
        "Collisions: Normal",
        "",
        "[V4+ Styles]",
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
        f"Style: SubPrimary,{font},{pri_sz},&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,2.8,1.4,2,{margin_lr},{margin_lr},{margin_v},1",
        f"Style: SubSecondary,{font},{sec_sz},&H007AE8FF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2.2,1.2,2,{margin_lr},{margin_lr},{margin_v},1",
        "",
        "[Events]",
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    ]

    pri_cues = parse_srt_file(primary_srt)
    sec_cues = parse_srt_file(secondary_srt) if (secondary_srt and os.path.isfile(secondary_srt)) else []

    def esc(lines: List[str]) -> str:
        return r"\N".join(lines).replace("{", r"\{").replace("}", r"\}")

    dialogues: List[str] = []
    if not sec_cues:
        for s, e, lines in pri_cues:
            dialogues.append(f"Dialogue: 0,{format_ass_time(s)},{format_ass_time(e)},SubPrimary,,0,0,0,,{esc(lines)}")
    else:
        # O((N+M) log(N+M)) sweep-line into ONE unified Layer-0 layout box -> mathematically zero overlap
        events: List[Tuple[int, int, int, Tuple[int, int, List[str]]]] = []
        for c in pri_cues:
            events.append((c[0], 1, 1, c))
            events.append((c[1], -1, 1, c))
        for c in sec_cues:
            events.append((c[0], 1, 2, c))
            events.append((c[1], -1, 2, c))
        events.sort(key=lambda x: (x[0], x[1]))

        cur_pri = None
        cur_sec = None
        merged: List[List[Any]] = []
        i, n = 0, len(events)
        while i < n:
            t = events[i][0]
            while i < n and events[i][0] == t:
                _, delta, track, cue = events[i]
                if track == 1:
                    if delta == -1:
                        if cur_pri is cue:
                            cur_pri = None
                    else:
                        cur_pri = cue
                else:
                    if delta == -1:
                        if cur_sec is cue:
                            cur_sec = None
                    else:
                        cur_sec = cue
                i += 1
            if i >= n:
                break
            t_next = events[i][0]
            if (t_next - t) < 40 or (cur_pri is None and cur_sec is None):
                continue
            if cur_pri and cur_sec:
                style = "SubPrimary"
                txt = f"{esc(cur_pri[2])}\\N{{\\rSubSecondary}}{esc(cur_sec[2])}"
            elif cur_pri:
                style = "SubPrimary"
                txt = esc(cur_pri[2])
            else:
                style = "SubSecondary"
                txt = esc(cur_sec[2])
            if merged and merged[-1][2] == style and merged[-1][3] == txt and (t - merged[-1][1]) <= 60:
                merged[-1][1] = t_next
            else:
                merged.append([t, t_next, style, txt])
        for s, e, style, txt in merged:
            dialogues.append(f"Dialogue: 0,{format_ass_time(s)},{format_ass_time(e)},{style},,0,0,0,,{txt}")

    Path(out_ass).write_text("\n".join(header + dialogues) + "\n", encoding="utf-8-sig")
