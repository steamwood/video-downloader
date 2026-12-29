#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Linux GPU/CPU encoder probe, video/audio inspection, lossless audio strip, and subtitle burn engine."""

import json
import os
import re
import select
import subprocess
import tempfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from vd_common import write_private
from vd_console import C, clear_progress_line, cprint, render_progress_bar
from vd_download import KeyCancelGuard, kill_process_group, write_url_shortcut_for_media
from vd_media import format_duration
from vd_subtitles import build_merged_ass, parse_srt_file

ENV: Any = None
_HOST: Any = None


def bind_host(mod: Any) -> None:
    global _HOST
    _HOST = mod


def _h(name: str, default: Any) -> Any:
    return getattr(_HOST, name, default) if _HOST is not None else default


def _missing(name: str):
    def _raise(*_a: Any, **_kw: Any) -> Any:
        raise RuntimeError(f"vd_transcode host not bound: {name}")
    return _raise


find_tool = _missing("find_tool")
find_ytdlp = _missing("find_ytdlp")
run_capture = _missing("run_capture")


def get_available_encoders() -> List[Dict[str, Any]]:
    if _h("ENV", ENV).encoders is not None:
        return _h("ENV", ENV).encoders
    ff = _h("find_tool", find_tool)("ffmpeg")
    encs: List[Dict[str, Any]] = []
    if ff:
        base = [ff, "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=black:s=256x256:d=0.1", "-frames:v", "2"]
        probes = [
            ("hevc_nvenc", True, "NVIDIA GPU: HEVC (H.265 省空间高速)", "NVENC", ["-c:v", "hevc_nvenc", "-preset", "p2", "-rc", "vbr", "-cq", "23", "-pix_fmt", "yuv420p"]),
            ("h264_nvenc", True, "NVIDIA GPU: H.264 (极速高兼容)", "NVENC", ["-c:v", "h264_nvenc", "-preset", "p2", "-rc", "vbr", "-cq", "21", "-pix_fmt", "yuv420p"]),
        ]
        has_nv = False
        for eid, is_gpu, lbl, short, args in probes:
            rc, _ = _h("run_capture", run_capture)(base + args + ["-f", "null", "-"], 6)
            if rc == 0:
                has_nv = True
                encs.append({"id": eid, "is_gpu": is_gpu, "label": lbl, "short": short})
        if not has_nv and os.path.exists("/dev/dri/renderD128"):
            for eid, lbl, codec in [
                ("hevc_vaapi", "Linux VAAPI GPU: HEVC (Intel/AMD 硬件加速)", "hevc_vaapi"),
                ("h264_vaapi", "Linux VAAPI GPU: H.264 (Intel/AMD 高兼容加速)", "h264_vaapi"),
            ]:
                rc, _ = _h("run_capture", run_capture)(
                    [ff, "-hide_banner", "-loglevel", "error", "-vaapi_device", "/dev/dri/renderD128", "-f", "lavfi", "-i", "color=c=black:s=256x256:d=0.1", "-frames:v", "2", "-vf", "format=nv12,hwupload", "-c:v", codec, "-f", "null", "-"],
                    6,
                )
                if rc == 0:
                    encs.append({"id": eid, "is_gpu": True, "label": lbl, "short": "VAAPI"})
    encs.append({"id": "libx264", "is_gpu": False, "label": "CPU 软件压制 (libx264，通用最稳)", "short": "CPU"})
    _h("ENV", ENV).encoders = encs
    return encs


def probe_video_info(media_path: str) -> Tuple[int, int, float, str]:
    ffp = _h("find_tool", find_tool)("ffprobe")
    if not ffp:
        raise RuntimeError("缺少 ffprobe，无法校验音视频轨道")
    rc, out = _h("run_capture", run_capture)([ffp, "-v", "error", "-show_entries",
                           "stream=codec_type,codec_name,width,height:format=duration", "-of", "json", media_path], 10)
    try:
        if rc != 0:
            raise ValueError
        data = json.loads(out)
        streams = data["streams"]
        video = next(st for st in streams if st["codec_type"] == "video")
        audio = next((st for st in streams if st["codec_type"] == "audio"), None)
        duration = data.get("format", {}).get("duration")
        return (int(video["width"]), int(video["height"]), float(duration or 0) if duration != "N/A" else 0.0,
                (audio.get("codec_name") or "unknown") if audio else "")
    except (ValueError, KeyError, TypeError, StopIteration) as exc:
        raise RuntimeError("ffprobe 未能读取有效的视频轨道") from exc


def strip_audio_if_present(media_path: str) -> None:
    _, _, _, acodec = _h("probe_video_info", probe_video_info)(media_path)
    if not acodec:
        return
    ff = _h("find_tool", find_tool)("ffmpeg")
    if not ff:
        raise RuntimeError("缺少 FFmpeg，无法移除音轨")
    p = Path(media_path)
    _h("cprint", cprint)(f"  [纯视频处理] 检测到原流含音轨 ({acodec})，正在无损剥离音轨...", C.CYAN)
    cmd = [ff, "-nostdin", "-hide_banner", "-loglevel", "error", "-i", str(p), "-map", "0:v:0", "-c:v", "copy", "-an", "-map_metadata", "0"]
    if p.suffix.lower() == ".mp4":
        cmd += ["-movflags", "+faststart"]
    with tempfile.TemporaryDirectory(dir=p.parent, prefix=".vd_audio_") as scratch:
        tmp = Path(scratch) / p.name
        if subprocess.run(cmd + [str(tmp)]).returncode or _h("probe_video_info", probe_video_info)(str(tmp))[3]:
            raise RuntimeError("剥离音轨失败，已保留原片")
        tmp.replace(p)
    _h("cprint", cprint)("  [纯视频完成] 已无损剥离音轨（仅保留视频画面）。", C.GREEN)


def burn_subtitles_on_video(
    video_path: str,
    pri_srt: str,
    sec_srt: Optional[str],
    hard_burn: bool,
    enc: Dict[str, Any],
    quality_tier: int,
    font_scale: float,
    delete_raw: bool,
    keep_ass: bool,
    source_url: str,
    state: Dict[str, Any],
    work_dir: Path,
) -> bool:
    ff = _h("find_tool", find_tool)("ffmpeg")
    if not ff:
        _h("cprint", cprint)("[失败] 未找到 ffmpeg，无法压制字幕。", C.RED)
        _h("write_url_shortcut_for_media", write_url_shortcut_for_media)(video_path, source_url, state)
        return False

    w, h, total_sec, acodec = _h("probe_video_info", probe_video_info)(video_path)
    p = Path(video_path).absolute()
    tag = "双语字幕" if sec_srt else "字幕"
    out_ext = ".mp4" if hard_burn else ".mkv"
    out_file = p.with_name(f"{p.stem} [{tag}]{out_ext}")
    if out_file.exists() or out_file.is_symlink():
        _h("cprint", cprint)(f"[失败] 已有同名成片，已保留原片和成片: {out_file}", C.RED)
        return False
    ass_path = work_dir / "merged.ass"
    build_merged_ass(pri_srt, sec_srt, str(ass_path), w, h, font_scale)

    meta_args = ["-map_metadata", "0"]
    if source_url:
        meta_args += ["-metadata", f"comment={source_url}", "-metadata", f"purl={source_url}"]

    if not hard_burn:
        _h("cprint", cprint)("正在软封装双语字幕到 MKV（无损秒完成）...", C.CYAN)
        cmd = [ff, "-hide_banner", "-loglevel", "warning", "-y", "-i", str(p), "-i", str(ass_path), "-map", "0:v:0", "-map", "0:a?", "-map", "1:0"] + meta_args + ["-c", "copy", "-disposition:s:0", "default", str(out_file)]
        r = subprocess.run(cmd)
        if r.returncode != 0 or not out_file.exists():
            out_file.unlink(missing_ok=True)
            _h("write_url_shortcut_for_media", write_url_shortcut_for_media)(video_path, source_url, state)
            _h("cprint", cprint)("[失败] MKV 封装失败，已保留原片。", C.RED)
            return False
    else:
        aud_args = ["-an"] if not acodec else (["-c:a", "copy"] if acodec in ("aac", "mp3", "ac3", "eac3", "opus") else ["-c:a", "aac", "-b:a", "192k"])
        aud_note = "纯视频无音轨" if not acodec else ("音轨无损直拷" if aud_args[1] == "copy" else "音轨转 AAC")
        chain = [enc]
        if enc["id"] != "libx264":
            chain.append({"id": "libx264", "is_gpu": False, "label": "CPU 软件压制 (libx264)", "short": "CPU"})

        ff_rc = 1
        for k, cur in enumerate(chain):
            if k > 0:
                _h("cprint", cprint)(f"[提示] 硬件编码未通过，自动回退为 {cur['label']}...", C.YELLOW)
            else:
                _h("cprint", cprint)(f"正在使用 {cur['label']} 硬压字幕（{aud_note}），请稍候...", C.CYAN)
            eid = cur["id"]
            pre_in: List[str] = []
            vf = "ass=merged.ass"
            if eid == "hevc_nvenc":
                cq = [23, 19, 27][quality_tier]
                v_args = ["-c:v", "hevc_nvenc", "-preset", "p5" if quality_tier == 1 else "p2", "-rc", "vbr", "-cq", str(cq), "-b:v", "0", "-tag:v", "hvc1", "-pix_fmt", "yuv420p"]
            elif eid == "h264_nvenc":
                cq = [21, 17, 25][quality_tier]
                v_args = ["-c:v", "h264_nvenc", "-preset", "p5" if quality_tier == 1 else "p2", "-rc", "vbr", "-cq", str(cq), "-b:v", "0", "-pix_fmt", "yuv420p"]
            elif eid in ("hevc_vaapi", "h264_vaapi"):
                pre_in = ["-vaapi_device", "/dev/dri/renderD128"]
                vf = "ass=merged.ass,format=nv12,hwupload"
                qp = [23, 19, 27][quality_tier] if eid == "hevc_vaapi" else [21, 17, 25][quality_tier]
                v_args = ["-c:v", eid, "-qp", str(qp)]
            else:
                crf = [19, 16, 23][quality_tier]
                preset = ["fast", "medium", "veryfast"][quality_tier]
                v_args = ["-c:v", "libx264", "-preset", preset, "-crf", str(crf), "-pix_fmt", "yuv420p"]

            cmd = [ff, "-nostdin", "-hide_banner", "-loglevel", "error", "-nostats", "-progress", "pipe:1", "-y"] + pre_in + ["-i", str(p), "-map", "0:v:0", "-map", "0:a?", "-vf", vf] + v_args + aud_args + meta_args + ["-movflags", "+faststart", str(out_file)]
            with _h("KeyCancelGuard", KeyCancelGuard)() as guard:
                proc = subprocess.Popen(cmd, cwd=str(work_dir), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
                assert proc.stdout is not None
                fd = proc.stdout.fileno()
                cur_sec, spd_num = 0.0, 0.0
                buf = b""
                while True:
                    if guard.poll_cancel():
                        _h("clear_progress_line", clear_progress_line)()
                        _h("cprint", cprint)("[已急停] 已立即终止字幕压制（无字幕原片完好保留）...", C.YELLOW)
                        _h("kill_process_group", kill_process_group)(proc)
                        proc.stdout.close()
                        out_file.unlink(missing_ok=True)
                        _h("write_url_shortcut_for_media", write_url_shortcut_for_media)(video_path, source_url, state)
                        return False
                    rdy, _, _ = select.select([fd], [], [], 0.1)
                    if rdy:
                        ch = os.read(fd, 4096)
                        if not ch:
                            break
                        buf += ch
                        while b"\n" in buf:
                            raw_l, buf = buf.split(b"\n", 1)
                            ln = raw_l.decode("utf-8", errors="ignore").strip()
                            if ln.startswith("out_time_us="):
                                try:
                                    cur_sec = max(0.0, int(ln.split("=", 1)[1]) / 1e6)
                                except ValueError:
                                    pass
                            elif ln.startswith("speed="):
                                m_s = re.search(r"([0-9.]+)x", ln)
                                if m_s:
                                    spd_num = float(m_s.group(1))
                            elif ln.startswith("progress="):
                                pct = 100.0 if ln == "progress=end" else (min(99.9, (cur_sec / total_sec) * 100.0) if total_sec > 0 else 0.0)
                                eta = format_duration((total_sec - cur_sec) / spd_num) if (spd_num > 0.01 and total_sec > cur_sec) else "--:--"
                                spd_t = f"速度 {spd_num:.1f}x" if spd_num > 0.01 else "编码中"
                                _h("render_progress_bar", render_progress_bar)(f"{cur['short']}压制", pct, f"{format_duration(cur_sec)}/{format_duration(total_sec)} | {spd_t} | 剩余 {eta} | Esc急停")
                    elif proc.poll() is not None:
                        break
                ff_rc = proc.wait()
                proc.stdout.close()
            if ff_rc == 0:
                _h("render_progress_bar", render_progress_bar)(f"{cur['short']}压制", 100.0, f"{format_duration(total_sec)}/{format_duration(total_sec)} | 完成", completed=True)
                break
            _h("clear_progress_line", clear_progress_line)()
        if ff_rc != 0 or not out_file.exists():
            out_file.unlink(missing_ok=True)
            _h("write_url_shortcut_for_media", write_url_shortcut_for_media)(video_path, source_url, state)
            _h("cprint", cprint)(f"[失败] 字幕压制失败（原片已保留: {video_path}）。", C.RED)
            return False

    try:
        _h("probe_video_info", probe_video_info)(str(out_file))
    except RuntimeError:
        _h("cprint", cprint)("[失败] 字幕成片校验失败，保留原片。", C.RED)
        return False
    if keep_ass and ass_path.exists():
        write_private(p.with_name(f"{p.stem} [{tag}].ass"), ass_path.read_bytes())
    _h("write_url_shortcut_for_media", write_url_shortcut_for_media)(str(out_file), source_url, state)
    if delete_raw and str(out_file) != video_path:
        p.unlink(missing_ok=True)
    elif not delete_raw:
        _h("write_url_shortcut_for_media", write_url_shortcut_for_media)(video_path, source_url, state)
    _h("cprint", cprint)(f"[成片完成] {out_file}", C.GREEN)
    return True


def fetch_subtitle_srt(ctx: Dict[str, Any], track: Dict[str, str], work_dir: Path, prefix: str, url: str, ep_spec: str = "") -> Optional[str]:
    yt = _h("find_ytdlp", find_ytdlp)()
    if not yt:
        return None
    cmd = [yt] + ctx["args"]
    if ep_spec:
        cmd += ["--yes-playlist", "-I", ep_spec]
    else:
        cmd += ["--no-playlist"]
    cmd += ["--skip-download", "--no-embed-thumbnail", "--no-write-thumbnail"]
    cmd.append("--write-subs" if track["source"] == "official" else "--write-auto-subs")
    # Isolate episodes: a failed fetch must not reuse an earlier episode's SRT.
    work_dir = Path(tempfile.mkdtemp(dir=work_dir, prefix=prefix + "_"))
    cmd += ["--sub-langs", track["code"], "--convert-subs", "srt", "-P", f"home:{work_dir}", "-P", f"subtitle:{work_dir}", "-o", f"{prefix}.%(ext)s", url]
    if subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        return None
    found = sorted(work_dir.glob(f"{prefix}*.srt"))
    return str(found[0]) if found and parse_srt_file(str(found[0])) else None
