"""Windows-only checks, with no host registration or browser access."""
import hashlib
import http.server
import json
import math
import os
import shutil
import statistics
import struct
import subprocess
import threading
import time
from pathlib import Path

from package_probe import ROOT, check

HERE = Path(__file__).resolve().parent


def call(cmd, src, env, stdin=b"", timeout=45, prompt_samples=None):
    start = time.perf_counter()
    p = subprocess.Popen(cmd, cwd=src, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW)
    try:
        if prompt_samples is None:
            out, err = p.communicate(stdin, timeout=timeout)
        else:
            # Timestamp the first prompt before providing input. Bound the wait even on a broken build.
            output = bytearray()
            ready = threading.Event()

            def reader():
                while True:
                    chunk = p.stdout.read1(8192)
                    if not chunk:
                        return
                    output.extend(chunk)
                    if not ready.is_set() and "请粘贴视频链接".encode() in output:
                        prompt_samples.append(round(1000 * (time.perf_counter() - start)))
                        ready.set()

            thread = threading.Thread(target=reader, daemon=True)
            thread.start()
            if not ready.wait(timeout):
                raise subprocess.TimeoutExpired(cmd, timeout)
            p.stdin.write(stdin)
            p.stdin.close()
            p.wait(timeout=timeout)
            thread.join(timeout=5)
            check(not thread.is_alive(), "menu output did not close")
            out, err = bytes(output), p.stderr.read()
            p.stdout.close()
            p.stderr.close()
    except subprocess.TimeoutExpired:
        # Only the disposable process tree started by this invocation.
        if p.poll() is None:
            subprocess.run([Path(env["SystemRoot"]) / "System32/taskkill.exe", "/PID", str(p.pid), "/T", "/F"],
                           stdout=subprocess.DEVNULL, timeout=10)
        p.wait(timeout=10)
        raise
    if p.returncode or err.strip():
        raise AssertionError(f"{Path(cmd[0]).name} rc={p.returncode} stderr={err[:600].decode('utf8','replace')}")
    return out


def host_check(command, src, env):
    def messages(payloads):
        data = b""
        for obj in payloads:
            part = json.dumps(obj).encode()
            data += struct.pack("<I", len(part)) + part
        raw = call(command, src, env, data)
        replies = []
        for _ in payloads:
            n, = struct.unpack("<I", raw[:4])
            replies.append(json.loads(raw[4:4+n]))
            raw = raw[4+n:]
        check(not raw, "unexpected host output")
        return replies

    ping = {"action": "ping"}
    first, = messages([ping])
    check(first["ok"] and first["guiReady"] and Path(first["baseDir"]).resolve() == src, "wrong ping.baseDir")
    replies = messages([ping, {"action":"download", "url":"file:///invalid"},
                        {"action":"download", "url":"https://example.org/x\ny"}, ping])
    check([r["ok"] for r in replies] == [True, False, False, True], "host framing")
    print("PASS", first["host"], first["version"], "baseDir matched, invalid requests rejected, ping recovered")


def bat_check(src, env, runs):
    bat = [Path(env["SystemRoot"]) / "System32/cmd.exe", "/d", "/c", "启动下载器.bat"]
    durations = []
    for _ in range(runs):
        menu = call(bat, src, env, b"q\r\n", prompt_samples=durations).decode("utf8", "replace")
        check(all("[" + k + "]" in menu for k in "HBKSODLPUACQ"), "menu keys")
        check("首次运行自动部署" not in menu and "剪贴板链接" not in menu, "unexpected bootstrap or clipboard")
    print("BAT to prompt ms", durations, "median", statistics.median(durations),
          "p95 nearest rank", sorted(durations)[math.ceil(0.95 * runs) - 1])
    media = src / "fixture.mp4"
    call([src / "ffmpeg.exe", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10",
          "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono", "-t", "1.5", "-c:v", "libx264",
          "-threads", "1", "-c:a", "aac", media], src, env)
    sample = media.read_bytes()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_HEAD(self):
            if self.path != "/fixture.mp4":
                self.send_error(404)
                return False
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(len(sample)))
            self.end_headers()
            return True

        def do_GET(self):
            if self.do_HEAD():
                self.wfile.write(sample)

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        url = f"http://127.0.0.1:{server.server_port}/fixture.mp4"
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for mode in ("1", "6"):
                data = (url + "\r\n" + mode + "\r\n\r\nq\r\n").encode()
                log = call(bat, src, env, data, 70).decode("utf8", "replace")
                check("[完成] 已保存到:" in log and "[失败]" not in log, "BAT mode " + mode)
                folder = src / "Downloads/127.0.0.1"
                files = list(folder.glob("*.mp4"))
                check(len(files) == (1 if mode == "1" else 2), "output count")
                if mode == "1":
                    original = files[0]
                    original_hash = hashlib.sha256(original.read_bytes()).digest()
                else:
                    check(hashlib.sha256(original.read_bytes()).digest() == original_hash, "original changed")
                output = next(f for f in files if ("[VideoOnly]" in f.name) == (mode == "6"))
                check(output.with_suffix(".url").read_bytes() ==
                      f"[InternetShortcut]\r\nURL={url}\r\n".encode(), "shortcut bytes")
                probe = call([src / "ffprobe.exe", "-v", "error", "-show_entries", "stream=codec_type",
                              "-of", "json", output], src, env)
                tracks = sorted(s["codec_type"] for s in json.loads(probe)["streams"])
                check(tracks == (["audio", "video"] if mode == "1" else ["video"]), "output tracks")
                print("PASS BAT loopback mode", mode, tracks, "matching .url", output.name)
        finally:
            server.shutdown()
            thread.join(timeout=5)


def desktop(base, src, env, evidence):
    result = call([*base, "-File", HERE / "forms.ps1", "-Evidence", evidence], src, env)
    print(result.decode("utf8", "replace").replace("\r\n", "\n").strip())
    for theme, options in (("dark", ["-ExpandForScreenshot"]), ("light", ["-PreviewQueue"])):
        dest = evidence / ("wpf-" + theme + ".png")
        start = time.perf_counter()
        call([*base, "-File", src / "gui_downloader.ps1", "-PreviewMode",
              "-ThemeOverride", theme, "-ScreenshotOut", dest, *options], src, env)
        image = dest.read_bytes()
        check(image.startswith(b"\x89PNG\r\n\x1a\n") and len(image) > 10000, "WPF image")
        print("PASS WPF preview", theme, struct.unpack(">II", image[16:24]),
              "whole process ms", round(1000 * (time.perf_counter() - start)))
    check(not any(Path(env["TEMP"]).glob("vd_gui_instance*")), "unexpected WPF registration")


def windows(args, work, src, env, evidence, run):
    system = Path(env["SystemRoot"])
    ps = system / "System32/WindowsPowerShell/v1.0/powershell.exe"
    pwsh = shutil.which("pwsh")
    env["PATH"] = os.pathsep.join(map(str, [src, ps.parent, system / "System32", system]))
    base = [ps, "-STA", "-NoProfile", "-ExecutionPolicy", "Bypass"]
    for exe in [ps, pwsh]:
        if not exe:
            print("SKIP optional PS7")
            continue
        run([exe, "-NoProfile", "-Command", "$PSVersionTable.PSVersion.ToString()"])
        run([exe, *base[1:], "-File", HERE / "windows_rules.ps1"])
    csc = system / "Microsoft.NET/Framework64/v4.0.30319/csc.exe"
    call([csc, "/nologo", "/target:exe", "/r:System.Web.Extensions.dll", "/out:native_host.exe",
          "native_host.cs"], src, env)
    host_check([src / "native_host.exe"], src, env)
    host_check([*base, "-File", src / "native_host.ps1"], src, env)
    if not args.tools:
        print("SKIP media, BAT and desktop (no --tools)")
        return
    tools = args.tools.resolve(strict=True)
    for name in ("yt-dlp", "ffmpeg", "ffprobe", "aria2c", "deno"):
        tool = tools / (name + ".exe")
        check(tool.resolve(strict=True).parent == tools, "unexpected tool path")
        local = src / tool.name
        shutil.copyfile(tool, local)
        option = "-version" if name.startswith("ff") else "--version"
        print(name, call([local, option], src, env).splitlines()[0].decode("utf8", "replace")[:100])
    for exe in [ps, pwsh]:
        if exe:
            print("legacy Windows suite", Path(exe).name)
            run([exe, *base[1:], "-File", ROOT / "tests/windows.ps1"])
    cfg = dict(DownloadDir=str(src / "Downloads"), AutoUpdate=False, UseAria2=False, GuideShown=True,
               CookieMode="file", PreferredEncoder="libx264")
    cfg.update({name + "LastCheck": "2099-01-01" for name in ("Deno", "Ffmpeg", "Aria2", "Launcher")})
    (src / "launcher.json").write_text(json.dumps(cfg), encoding="utf8")
    # Ignore user and system yt-dlp configuration. Only this disposable copy is changed.
    conf = src / "yt-dlp.conf"
    conf.write_text("--ignore-config\n--no-cache-dir\n" + conf.read_text(encoding="utf8"), encoding="utf8")
    bat_check(src, env, args.runs)
    if args.desktop:
        desktop(base, src, env, evidence)
    else:
        print("SKIP desktop (--desktop not selected)")
