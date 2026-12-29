#!/usr/bin/env bash
set -euxo pipefail

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl python3 python3-tk xvfb xauth ffmpeg aria2 yt-dlp equivs

echo "=== [1] Verify apt yt-dlp is installed ==="
dpkg-query -W -f='${Status}\t${Version}\n' yt-dlp
APT_VER="$(/usr/bin/yt-dlp --version)"
echo "APT yt-dlp version: ${APT_VER}"

echo "=== [2] Install v1.6.3 .deb then upgrade to v1.7.0 .deb ==="
apt-get install -y /debs/video-downloader_1.6.3_all.deb
dpkg-query -W -f='${Status}\t${Version}\n' video-downloader
apt-get install -y /debs/video-downloader_1.7.0_all.deb
dpkg-query -W -f='${Status}\t${Version}\n' video-downloader | grep -q "1.7.0"
python3 --version
python3 -m py_compile /usr/share/video-downloader/*.py
grep -q -- "--windows-filenames" /usr/share/video-downloader/yt-dlp.conf
! grep -q -- "--restrict-filenames" /usr/share/video-downloader/yt-dlp.conf

echo "=== [3] Create unprivileged non-sudo user tester ==="
useradd -m -s /bin/bash tester

echo "=== [4] Test A: apt yt-dlp present + PATH hijacked (/usr/bin first) + non-sudo user ==="
su - tester -c '
set -euxo pipefail
export PATH="/usr/bin:/bin:$HOME/.local/share/video-downloader/bin"
video-downloader --version | tee /tmp/ver_before.txt
grep -q "(apt: /usr/bin/yt-dlp)" /tmp/ver_before.txt
video-downloader --check | tee /tmp/check_before.txt
grep -q "系统 apt 版" /tmp/check_before.txt

python3 - << "PY"
import json, os, struct, subprocess, sys
sys.path.insert(0, "/usr/share/video-downloader")
import vd_common, video_downloader as vd

state = vd.load_state()
# 4a) Real upstream update with SHA2-256SUMS verification (no sudo, apt yt-dlp still installed!)
assert vd.install_or_update_ytdlp(state, "实网更新") is True
managed = vd_common.BIN_DIR / "yt-dlp"
assert managed.is_file() and os.access(managed, os.X_OK)
new_ver = subprocess.check_output([str(managed), "--version"], text=True).strip()
print("Managed yt-dlp version after real update:", new_ver)

# 4b) Verify PATH priority: even with /usr/bin FIRST, CLI and resolver pick managed binary!
assert vd.find_ytdlp() == str(managed)
assert vd_common.resolve_ytdlp() == str(managed)

# 4c) Native host ping consistency
payload = json.dumps({"action": "ping"}).encode()
raw = subprocess.check_output(
    ["/usr/share/video-downloader/native_host.py"],
    input=struct.pack("<I", len(payload)) + payload,
    env=dict(os.environ, PATH="/usr/bin:/bin:" + str(vd_common.BIN_DIR)),
)
n = struct.unpack("<I", raw[:4])[0]
ping = json.loads(raw[4:4+n])
print("Native host ping:", ping)
assert ping["ok"] is True
assert ping["version"] == "v1.7.0"
assert ping["ytdlpManaged"] is True
assert ping["ytdlpPath"] == str(managed)

# 4d) Rollback check: SHA-256 mismatch leaves managed binary intact with new_ver!
orig_fetch = vd.curl_fetch_text
vd.curl_fetch_text = lambda *a, **kw: ("0" * 64) + "  yt-dlp_linux\n" + ("0" * 64) + "  yt-dlp\n"
try:
    assert vd.install_or_update_ytdlp(state, "校验失败测试") is False
finally:
    vd.curl_fetch_text = orig_fetch
assert subprocess.check_output([str(managed), "--version"], text=True).strip() == new_ver

# 4e) Rollback check: Network failure leaves managed binary intact!
orig_eff = vd.curl_effective_url
vd.curl_effective_url = lambda *a, **kw: ""
try:
    assert vd.install_or_update_ytdlp(state, "断网测试") is False
finally:
    vd.curl_effective_url = orig_eff
assert subprocess.check_output([str(managed), "--version"], text=True).strip() == new_ver

# 4f) apt-get -s remove yt-dlp dry-run works for non-sudo user (sole package -> can_remove=True)
sim = vd.inspect_apt_ytdlp_removal()
print("apt-get -s remove (no rdeps):", sim["reason"], sim["removed"])
assert sim["can_remove"] is True and sim["removed"] == ["yt-dlp"]

# 4g) Legacy config upgrade and non-interactive path-only change with a CJK file.
vd.LOCAL_CONF.write_text("-o \"%(title)s [%(id)s].%(ext)s\"\n--restrict-filenames\n", encoding="utf-8")
vd.load_state()
migrated_conf = vd.LOCAL_CONF.read_text(encoding="utf-8")
assert "--restrict-filenames" not in migrated_conf and "--windows-filenames" in migrated_conf

old_dl = vd.Path.home() / "old_vd_dl"
new_dl = vd.Path.home() / "new_vd_dl"
(old_dl / "Bilibili").mkdir(parents=True, exist_ok=True)
(old_dl / "Bilibili" / "挑战和夜师傅深情对视 [BV1khCRzQE3E].mp4").write_bytes(b"cjk-video")
state["DownloadDir"] = str(old_dl)
assert vd.change_download_dir(state, str(new_dl), interactive=False) is True
assert vd.Path(state["DownloadDir"]) == new_dl and new_dl.is_dir()
assert (old_dl / "Bilibili" / "挑战和夜师傅深情对视 [BV1khCRzQE3E].mp4").read_bytes() == b"cjk-video"
assert not (new_dl / "Bilibili").exists()
PY

# Verify CLI entrypoints actually report and invoke the NEW managed binary!
video-downloader --version | tee /tmp/ver_after.txt
grep -q "(managed: $HOME/.local/share/video-downloader/bin/yt-dlp)" /tmp/ver_after.txt
video-downloader --check | tee /tmp/check_after.txt
grep -q "独立可更新内核" /tmp/check_after.txt

# Verify GUI (--gui-job) entry point under Xvfb resolves identical managed binary
xvfb-run -a python3 - << "PY"
import sys, tkinter as tk
sys.path.insert(0, "/usr/share/video-downloader")
import vd_common, video_downloader as vd
root = tk.Tk(); root.withdraw(); root.destroy()
assert vd.find_ytdlp() == str(vd_common.BIN_DIR / "yt-dlp")
print("GUI Tk + managed yt-dlp verified:", vd.find_ytdlp())
PY
'

echo "=== [5] Test B: Reverse dependency guard on apt-get -s remove yt-dlp ==="
mkdir -p /tmp/rdep
cd /tmp/rdep
cat > dummy-rdep.ctl << 'EOF'
Section: misc
Priority: optional
Standards-Version: 3.9.2
Package: dummy-needs-ytdlp
Version: 1.0
Depends: yt-dlp
Description: Dummy test package depending on yt-dlp
EOF
equivs-build dummy-rdep.ctl
dpkg -i dummy-needs-ytdlp_1.0_all.deb
su - tester -c 'python3 -c "import sys; sys.path.insert(0, \"/usr/share/video-downloader\"); import video_downloader as vd; r = vd.inspect_apt_ytdlp_removal(); print(r[\"reason\"], r[\"extra\"]); assert r[\"can_remove\"] is False and r[\"reason\"] == \"reverse_deps\" and \"dummy-needs-ytdlp\" in r[\"extra\"]"'
dpkg -r dummy-needs-ytdlp

echo "=== [6] Test C: Clean user with NO apt yt-dlp installed ==="
apt-get remove -y yt-dlp
test ! -e /usr/bin/yt-dlp
useradd -m -s /bin/bash noapt
su - noapt -c '
set -euxo pipefail
python3 - << "PY"
import sys
sys.path.insert(0, "/usr/share/video-downloader")
import vd_common, video_downloader as vd
state = vd.load_state()
assert vd.find_ytdlp() is None
assert vd.ensure_core_dependencies(state) is True
assert vd.find_ytdlp() == str(vd_common.BIN_DIR / "yt-dlp")
PY
video-downloader --version | grep -q "(managed:"
'

echo "=== [7] Test D: Downgrade / rollback v1.7.0 .deb -> v1.6.3 .deb ==="
apt-get install -y --allow-downgrades /debs/video-downloader_1.6.3_all.deb
dpkg-query -W -f='${Status}\t${Version}\n' video-downloader | grep -q "1.6.3"
test -x /home/tester/.local/share/video-downloader/bin/yt-dlp
test -f /home/tester/.config/video-downloader/launcher.json

echo "=== ALL E2E CHECKS PASSED ==="
