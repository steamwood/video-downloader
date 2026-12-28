"""Regression tests for Linux independent updatable yt-dlp core and safe optional apt migration."""

import hashlib
import io
import json
import os
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(os.environ.get("VD_SOURCE", Path(__file__).resolve().parents[1]))
LINUX = ROOT / "linux"
sys.path.insert(0, str(LINUX))
import native_host as host  # noqa: E402
import vd_common  # noqa: E402
import video_downloader as app  # noqa: E402


def make_fake_ytdlp_script(path: Path, version: str, pad_bytes: int = 12000) -> str:
    body = (
        "#!/bin/sh\n"
        f'if [ "$1" = "--version" ]; then echo "{version}"; exit 0; fi\n'
        f'echo "EXEC:{version}:$0"\n'
        "exit 0\n"
        + ("#" * pad_bytes)
        + "\n"
    )
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return hashlib.sha256(path.read_bytes()).hexdigest()


def make_broken_binary(path: Path, pad_bytes: int = 12000) -> str:
    body = "#!/bin/sh\necho 'broken' >&2\nexit 127\n" + ("#" * pad_bytes) + "\n"
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)
    return hashlib.sha256(path.read_bytes()).hexdigest()


def frame(obj):
    b = json.dumps(obj).encode("utf-8")
    return struct.pack("<I", len(b)) + b


class LinuxYtdlpCoreTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.cfg_dir = self.root / "config"
        self.bin_dir = self.root / "data" / "bin"
        self.sys_bin = self.root / "usr_bin"
        self.dl_dir = self.root / "downloads"
        for d in (self.cfg_dir, self.bin_dir, self.sys_bin, self.dl_dir):
            d.mkdir(parents=True, exist_ok=True)
        self.state = dict(app.default_state(), DownloadDir=str(self.dl_dir))

        patches = [
            patch.object(vd_common, "CONFIG_DIR", self.cfg_dir),
            patch.object(vd_common, "BIN_DIR", self.bin_dir),
            patch.object(vd_common, "MANAGED_YTDLP", self.bin_dir / "yt-dlp"),
            patch.object(app, "CONFIG_DIR", self.cfg_dir),
            patch.object(app, "BIN_DIR", self.bin_dir),
            patch.object(app, "STATE_FILE", self.cfg_dir / "launcher.json"),
            patch.object(app, "LOCAL_CONF", self.cfg_dir / "yt-dlp.conf"),
            patch.object(host, "CONFIG_DIR", self.cfg_dir),
            patch.object(host, "BIN_DIR", self.bin_dir),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def test_managed_path_beats_system_path_regardless_of_PATH_order(self):
        sys_yt = self.sys_bin / "yt-dlp"
        managed_yt = self.bin_dir / "yt-dlp"
        make_fake_ytdlp_script(sys_yt, "2023.03.04")
        make_fake_ytdlp_script(managed_yt, "2026.12.28")

        # Put system bin BEFORE managed BIN_DIR in PATH
        poisoned_path = f"{self.sys_bin}{os.pathsep}{self.bin_dir}{os.pathsep}{os.environ.get('PATH', '')}"
        with patch.dict(os.environ, {"PATH": poisoned_path}):
            resolved = app.find_ytdlp()
            self.assertEqual(resolved, str(managed_yt))
            info = vd_common.ytdlp_runtime_info(bin_dir=self.bin_dir)
            self.assertTrue(info["is_managed"])
            self.assertEqual(info["active_path"], str(managed_yt))
            out = subprocess.check_output([resolved, "--version"], text=True).strip()
            self.assertEqual(out, "2026.12.28")

    def test_symlink_in_managed_dir_is_rejected(self):
        sys_yt = self.sys_bin / "yt-dlp"
        make_fake_ytdlp_script(sys_yt, "2023.03.04")
        (self.bin_dir / "yt-dlp").symlink_to(sys_yt)
        self.assertIsNone(app.find_ytdlp(prefer_managed_only=True))

    def test_atomic_update_verifies_sha256_and_replaces_existing_binary(self):
        managed_yt = self.bin_dir / "yt-dlp"
        make_fake_ytdlp_script(managed_yt, "2025.01.01")

        fixture_dir = self.root / "fixtures"
        fixture_dir.mkdir()
        new_bin = fixture_dir / "yt-dlp_linux"
        new_sha = make_fake_ytdlp_script(new_bin, "2026.12.28")
        sums_text = f"{new_sha}  yt-dlp_linux\n"

        def fake_dl(url, dest, proxy=""):
            if url.endswith("/yt-dlp_linux"):
                dest.write_bytes(new_bin.read_bytes())
                return True
            return False

        with (
            patch.object(app, "curl_effective_url", return_value="https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.28"),
            patch.object(app, "curl_fetch_text", return_value=sums_text),
            patch.object(app, "download_file_curl", side_effect=fake_dl),
            patch.object(app, "ytdlp_candidate_assets", return_value=["yt-dlp_linux", "yt-dlp"]),
            patch.object(app, "get_apt_ytdlp_status", return_value={"installed": True, "version": "2024.04.09-1", "path": "/usr/bin/yt-dlp"}),
        ):
            ok = app.install_or_update_ytdlp(self.state, "测试更新")
            self.assertTrue(ok)
            self.assertEqual(app.ENV.ytdlp_ver, "2026.12.28")
            self.assertTrue(app.ENV.ytdlp_managed)
            out = subprocess.check_output([str(managed_yt), "--version"], text=True).strip()
            self.assertEqual(out, "2026.12.28")
            # Ensure no leftover temp files remain
            self.assertEqual([p.name for p in self.bin_dir.iterdir()], ["yt-dlp"])

    def test_update_falls_back_to_zipimport_asset_when_native_elf_fails_smoke_test(self):
        fixture_dir = self.root / "fixtures"
        fixture_dir.mkdir()
        bad_elf = fixture_dir / "yt-dlp_linux"
        bad_sha = make_broken_binary(bad_elf)
        good_py = fixture_dir / "yt-dlp"
        good_sha = make_fake_ytdlp_script(good_py, "2026.12.28")
        sums_text = f"{bad_sha}  yt-dlp_linux\n{good_sha}  yt-dlp\n"

        def fake_dl(url, dest, proxy=""):
            if url.endswith("/yt-dlp_linux"):
                dest.write_bytes(bad_elf.read_bytes())
                return True
            if url.endswith("/yt-dlp"):
                dest.write_bytes(good_py.read_bytes())
                return True
            return False

        with (
            patch.object(app, "curl_effective_url", return_value="https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.28"),
            patch.object(app, "curl_fetch_text", return_value=sums_text),
            patch.object(app, "download_file_curl", side_effect=fake_dl),
            patch.object(app, "ytdlp_candidate_assets", return_value=["yt-dlp_linux", "yt-dlp"]),
            patch.object(app, "get_apt_ytdlp_status", return_value={"installed": False, "version": "", "path": ""}),
        ):
            ok = app.install_or_update_ytdlp(self.state, "回退测试")
            self.assertTrue(ok)
            out = subprocess.check_output([str(self.bin_dir / "yt-dlp"), "--version"], text=True).strip()
            self.assertEqual(out, "2026.12.28")
            self.assertEqual([p.name for p in self.bin_dir.iterdir()], ["yt-dlp"])

    def test_network_failure_preserves_existing_managed_binary(self):
        managed_yt = self.bin_dir / "yt-dlp"
        make_fake_ytdlp_script(managed_yt, "2025.10.10")
        with patch.object(app, "curl_effective_url", return_value=""):
            self.assertFalse(app.install_or_update_ytdlp(self.state, "断网测试"))
        out = subprocess.check_output([str(managed_yt), "--version"], text=True).strip()
        self.assertEqual(out, "2025.10.10")
        self.assertEqual([p.name for p in self.bin_dir.iterdir()], ["yt-dlp"])

    def test_sha256_mismatch_rolls_back_and_preserves_old_binary(self):
        managed_yt = self.bin_dir / "yt-dlp"
        make_fake_ytdlp_script(managed_yt, "2025.10.10")

        fixture_dir = self.root / "fixtures"
        fixture_dir.mkdir()
        tampered = fixture_dir / "yt-dlp_linux"
        make_fake_ytdlp_script(tampered, "2026.99.99")
        wrong_sha = "0" * 64
        sums_text = f"{wrong_sha}  yt-dlp_linux\n"

        def fake_dl(url, dest, proxy=""):
            dest.write_bytes(tampered.read_bytes())
            return True

        with (
            patch.object(app, "curl_effective_url", return_value="https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.28"),
            patch.object(app, "curl_fetch_text", return_value=sums_text),
            patch.object(app, "download_file_curl", side_effect=fake_dl),
            patch.object(app, "ytdlp_candidate_assets", return_value=["yt-dlp_linux"]),
        ):
            self.assertFalse(app.install_or_update_ytdlp(self.state, "篡改测试"))

        out = subprocess.check_output([str(managed_yt), "--version"], text=True).strip()
        self.assertEqual(out, "2025.10.10")
        self.assertEqual([p.name for p in self.bin_dir.iterdir()], ["yt-dlp"])

    def test_corrupt_binary_fails_smoke_test_and_preserves_old_binary(self):
        managed_yt = self.bin_dir / "yt-dlp"
        make_fake_ytdlp_script(managed_yt, "2025.10.10")

        fixture_dir = self.root / "fixtures"
        fixture_dir.mkdir()
        bad = fixture_dir / "yt-dlp"
        bad_sha = make_broken_binary(bad)
        sums_text = f"{bad_sha}  yt-dlp\n"

        def fake_dl(url, dest, proxy=""):
            dest.write_bytes(bad.read_bytes())
            return True

        with (
            patch.object(app, "curl_effective_url", return_value="https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.28"),
            patch.object(app, "curl_fetch_text", return_value=sums_text),
            patch.object(app, "download_file_curl", side_effect=fake_dl),
            patch.object(app, "ytdlp_candidate_assets", return_value=["yt-dlp"]),
        ):
            self.assertFalse(app.install_or_update_ytdlp(self.state, "损坏测试"))

        out = subprocess.check_output([str(managed_yt), "--version"], text=True).strip()
        self.assertEqual(out, "2025.10.10")
        self.assertEqual([p.name for p in self.bin_dir.iterdir()], ["yt-dlp"])

    def test_ensure_core_bootstraps_when_apt_ytdlp_is_recent_and_auto_update_on(self):
        sys_yt = self.sys_bin / "yt-dlp"
        make_fake_ytdlp_script(sys_yt, "2026.12.20")  # Recent (<60 days), yet apt-managed!
        poisoned_path = f"{self.sys_bin}{os.pathsep}{os.environ.get('PATH', '')}"
        with (
            patch.dict(os.environ, {"PATH": poisoned_path}),
            patch.object(app, "is_apt_managed_ytdlp", return_value=True),
            patch.object(app, "install_or_update_ytdlp", return_value=True) as inst,
            patch.object(app, "find_tool", return_value="/usr/bin/ffmpeg"),
        ):
            self.assertTrue(app.ensure_core_dependencies(self.state))
            inst.assert_called_once()

    def test_ensure_core_respects_auto_update_off_when_system_ytdlp_present(self):
        sys_yt = self.sys_bin / "yt-dlp"
        make_fake_ytdlp_script(sys_yt, "2024.04.09")
        self.state["AutoUpdate"] = False
        poisoned_path = f"{self.sys_bin}{os.pathsep}{os.environ.get('PATH', '')}"
        with (
            patch.dict(os.environ, {"PATH": poisoned_path}),
            patch.object(app, "is_apt_managed_ytdlp", return_value=True),
            patch.object(app, "install_or_update_ytdlp") as inst,
            patch.object(app, "find_tool", return_value="/usr/bin/ffmpeg"),
        ):
            self.assertFalse(app.ensure_core_dependencies(self.state))
            inst.assert_not_called()

    def test_parse_apt_simulate_remove_single_and_reverse_deps(self):
        sole_out = (
            "NOTE: This is only a simulation!\n"
            "Reading package lists...\n"
            "The following packages will be REMOVED:\n"
            "  yt-dlp\n"
            "0 upgraded, 0 newly installed, 1 to remove and 0 not upgraded.\n"
        )
        self.assertEqual(app.parse_apt_simulate_remove(sole_out), ["yt-dlp"])

        rdep_out = (
            "NOTE: This is only a simulation!\n"
            "The following packages will be REMOVED:\n"
            "  foo-player bar-helper:amd64\n"
            "  yt-dlp\n"
            "0 upgraded, 0 newly installed, 3 to remove and 0 not upgraded.\n"
        )
        self.assertEqual(app.parse_apt_simulate_remove(rdep_out), ["foo-player", "bar-helper", "yt-dlp"])

    def test_inspect_apt_removal_blocks_reverse_deps_and_never_uses_autoremove(self):
        sim_stdout = (
            "The following packages will be REMOVED:\n"
            "  my-video-suite yt-dlp\n"
            "0 upgraded, 0 newly installed, 2 to remove and 0 not upgraded.\n"
        )
        with (
            patch.object(app, "get_apt_ytdlp_status", return_value={"installed": True, "version": "2024.04.09-1", "path": "/usr/bin/yt-dlp"}),
            patch("shutil.which", return_value="/usr/bin/apt-get"),
            patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, sim_stdout, "")) as run_mock,
        ):
            res = app.inspect_apt_ytdlp_removal()
            self.assertFalse(res["can_remove"])
            self.assertEqual(res["reason"], "reverse_deps")
            self.assertEqual(res["extra"], ["my-video-suite"])
            called_cmd = run_mock.call_args[0][0]
            self.assertEqual(called_cmd, ["/usr/bin/apt-get", "-s", "remove", "yt-dlp"])
            self.assertNotIn("autoremove", " ".join(called_cmd))

    def test_offer_safe_apt_removal_handles_no_sudo_gracefully(self):
        make_fake_ytdlp_script(self.bin_dir / "yt-dlp", "2026.12.28")
        with (
            patch.object(app, "inspect_apt_ytdlp_removal", return_value={"can_remove": True, "reason": "ok", "removed": ["yt-dlp"], "extra": [], "output": ""}),
            patch("sys.stdin", io.StringIO("REMOVE\n")),
            patch("os.geteuid", return_value=1000, create=True),
            patch("shutil.which", return_value=None),
            patch("subprocess.run") as run_mock,
        ):
            # Even if stdin is mocked non-tty or sudo missing, never calls subprocess.run!
            self.assertFalse(app.offer_safe_apt_ytdlp_removal(self.state))
            run_mock.assert_not_called()

    def test_native_host_ping_reports_managed_ytdlp_consistently(self):
        managed_yt = self.bin_dir / "yt-dlp"
        make_fake_ytdlp_script(managed_yt, "2026.12.28")
        env = dict(
            os.environ,
            XDG_DATA_HOME=str(self.root / "data_xdg"),
            XDG_CONFIG_HOME=str(self.cfg_dir),
            PATH=f"{self.sys_bin}{os.pathsep}{os.environ.get('PATH', '')}",
        )
        xdg_bin = self.root / "data_xdg" / "video-downloader" / "bin"
        xdg_bin.mkdir(parents=True, exist_ok=True)
        xdg_yt = xdg_bin / "yt-dlp"
        make_fake_ytdlp_script(xdg_yt, "2026.12.28")
        make_fake_ytdlp_script(self.sys_bin / "yt-dlp", "2023.03.04")

        raw = subprocess.check_output(
            [sys.executable, str(LINUX / "native_host.py")],
            input=frame({"action": "ping"}),
            env=env,
            timeout=5,
        )
        (length,) = struct.unpack("<I", raw[:4])
        resp = json.loads(raw[4 : 4 + length])
        self.assertTrue(resp["ok"])
        self.assertTrue(resp["ytdlpManaged"])
        self.assertEqual(resp["ytdlpPath"], str(xdg_yt))


if __name__ == "__main__":
    unittest.main()
