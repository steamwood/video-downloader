"""Read-only candidate matrix. Reuse the S3 drivers against isolated synthetic outputs."""
import argparse
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import check

BV = "BV1khCRzQE3E"
BILI = f"https://www.bilibili.com/video/{BV}/"
YT = "https://youtu.be/ExAmple1234"
# An exact host and item ID must be recoverable from the original link.
VALID = [
    (f"[{BV}] [双语字幕]", BILI), ("[ExAmple1234] [字幕]", YT),
    (f"[{BV}]", BILI + "?p=2"), (f"[{BV}_p2]", BILI + "?p=2"), ("[av123_p3]", "https://www.bilibili.com/video/av123?p=3"),
    (f"[{BV}] [30080+30280]", BILI), (f"[{BV}-30080+30280] [字幕]", BILI),
    ("[VideoOnly] [ExAmple1234-137]", YT), ("[ExAmple1234] [VideoOnly]", YT),
    ("[ab-c_de-137+140]", "https://youtube.com/watch?v=ab-c_de"),
    ("[ep123]", "https://www.bilibili.com/bangumi/play/ep123"),
    ("[ss123]", "https://www.bilibili.com/bangumi/play/ss123"),
    ("[12345]", "https://www.douyin.com/video/12345"),
    ("[12345]", "https://x.com/test/status/12345"),
    ("[12345]", "https://twitter.com/test/status/12345"),
    ("[12345]", "https://www.tiktok.com/@test/video/12345"),
    ("[12345]", "https://player.vimeo.com/video/12345"),
    ("[sm12345]", "https://www.nicovideo.jp/watch/sm12345"),
    ("[12345]", "https://www.twitch.tv/videos/12345"),
    ("[abc-123]", "https://www.instagram.com/reel/abc-123/"),
]
INVALID = [
    (f"[{BV}_p2]", BILI), (f"[{BV}_p2]", BILI + "?p=3"),
    (f"[{BV}_p2]", BILI + "?p=2&p=3"), (f"[{BV}_p2]", BILI + "?p=2&%70=3"),
    ("[ep123]", "https://www.bilibili.com/bangumi/play/ep124"),
    ("[12345]", "https://www.douyin.com.evil.test/video/12345"),
    ("[12345]", "https://www.douyin.com/video/123456"),
    ("[12345]", "https://x.com/user/status/123456?item=12345"),
    ("[12345]", "https://unverified.example/video/12345"),
    ("[ExAmple1234] [edit]", YT), ("[ExAmple1234-other]", YT),
    ("[ExAmple1234] [字幕]", "https://youtu.be/EXAMPLE1234"),
    (f"[{BV}]", f"https://www.bilibili.com/other/../video/{BV}"),
    (f"[{BV}]", "https://b23.tv/video/" + BV),
]


def run(engine):
    windows = engine != "python"
    ext = ".url" if windows else ".desktop"
    with tempfile.TemporaryDirectory(prefix="vd-out-") as tmp:
        home = Path(tmp).resolve()
        rows, expected = [], {}

        def add(tag, url, accepted, *, companions=(), ignored=(), conflict=False, folder=""):
            name = str(len(rows))
            base = home / name
            old = base / "old"
            stem = "P02 - 正片 " + tag
            shortcut = ("[InternetShortcut]\r\nURL=" + url + "\r\n" if windows else
                        "[Desktop Entry]\nEncoding=UTF-8\nType=Link\nName=" + stem + "\nURL=" + url + "\nIcon=text-html\n")
            parts = [ext, ".mp4", *companions]
            for suffix in [*parts, *ignored]:
                value = shortcut if suffix == ext else "fixture"
                if suffix == ".xml" and suffix in companions:
                    value = '<?xml version="1.0"?><i><chatserver>chat.bilibili.com</chatserver><d p="1,2">ok</d></i>'
                check.write(old / folder / (stem + suffix), value)
            if conflict:
                check.write(base / "new" / folder / (stem + companions[-1]), "rival")
            check.write(base / "launcher.json", json.dumps(dict(DownloadDir=str(old), AutoUpdate=False)))
            rows.append(dict(name=name, action="plan", target="new"))
            dest = stem + (" (migrated_1)" if conflict else "")
            expected[name] = {str(Path(folder) / (stem + s)): str(Path(folder) / (dest + s))
                              for s in parts} if accepted else {}

        for tag, url in VALID:
            add(tag, url, True)
        for tag, url in INVALID:
            add(tag, url, False)
        add(f"[{BV}]", BILI, True, companions=(".jpn.srt", ".eng.vtt", ".zho-Hans.ass", ".danmaku.xml"),
            ignored=(".notes.xml", ".srt.bak"), conflict=True)
        add(f"[{BV}]", BILI, True, companions=(".xml",), conflict=True)
        add(f"[{BV}]", BILI, True, ignored=(".xml",))
        add("[ExAmple1234]", YT, True, ignored=(".xml", ".danmaku.xml"))
        add(f"[{BV}] [字幕]", BILI, True, companions=(".ass",), conflict=True)
        add(f"[{BV}_p2]", BILI + "?p=2", False, ignored=(".mp4.part",))
        add(f"[{BV}]", BILI, True, folder="合集2025~2026")
        add(f"[{BV}]", BILI, True, folder="season~10")
        sibling = home / rows[-1]["name"]
        blocked = "blocked"
        for bad in ([blocked, "ALPHA~10"] if windows else [blocked]):
            for file in (sibling / "old" / "season~10").iterdir():
                check.write(sibling / "old" / bad / file.name, file.read_text(encoding="utf8"))
        check.write(sibling / "new" / blocked, "a file, not a directory")
        for pick in ("take", "absolute", "forged", "partial", "two-media", "outside", "wildcard", "empty"):
            name = str(len(rows))
            base = home / name
            old = base / "old"
            src = old / "folder" / "custom.mp4"
            check.write(src)
            check.write(src.with_suffix(".eng.srt"))
            check.write(src.with_name("not-selected.mp4"))
            check.write(base / "launcher.json", json.dumps(dict(DownloadDir=str(old), AutoUpdate=False)))
            if pick == "forged":
                check.write(src.with_suffix(ext), "URL=file:///bad")
            if pick == "partial":
                check.write(src.with_suffix(".mp4.part"))
            if pick == "two-media":
                check.write(src.with_suffix(".mkv"))
            if pick == "outside":
                check.write(base / "custom.mp4")
            selected = {"absolute": str(src), "outside": "../custom.mp4", "wildcard": "folder/*.mp4",
                        "empty": ""}.get(pick, str(src.relative_to(old)))
            rows.append(dict(name=name, action="plan", target="new", selected=selected))
            expected[name] = ({str(p.relative_to(old)): str(p.relative_to(old)) for p in (src, src.with_suffix(".eng.srt"))}
                              if pick in ("take", "absolute") else {})
        before = {r["name"]: check.snapshot(home / r["name"]) for r in rows}
        if windows:
            check.write(home / "cases.json", json.dumps(rows))
            subprocess.run([shutil.which(engine), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                            HERE / "driver.ps1", "-Sandbox", home], check=True, timeout=50, stdin=subprocess.DEVNULL)
            results = json.loads((home / "result.json").read_text(encoding="utf8"))
        else:
            check.linux_rules.isolate(tmp)
            results = {r["name"]: check.python_case(check.linux_rules.app, home / r["name"], r) for r in rows}
        failures = 0
        for name, want in expected.items():
            got = results[name]
            actual = {f["source"]: f["target"] for f in got.get("pairs", [])}
            if "error" not in got:  # both drivers probe completed plans
                before[name]["old/late.bin"] = b"late"
            assert check.snapshot(home / name) == before[name], name
            if got.get("families") != int(bool(want)) or actual != want:
                print("FAIL", name, got.get("error", actual), "expected", want)
                failures += 1
        print(engine, "outputs passed", len(rows) - failures, "failed", failures)
        return bool(failures)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("engine", choices=["python", "powershell", "pwsh"])
    sys.exit(run(parser.parse_args().engine))
