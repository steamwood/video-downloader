"""Offline Phase 0 replay. Runs this checkout's tests against one Git commit."""
import argparse
import contextlib
import datetime
import os
import platform
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from package_probe import BASE, ROOT, check, git, measure, snapshot


def isolated_env(work, src):
    # No inherited VD_SOURCE, personal proxies, shell profiles or browser state.
    env = {k: os.environ[k] for k in ("SystemRoot", "WINDIR", "COMSPEC", "PATHEXT", "PATH",
                                       "ProgramFiles", "ProgramFiles(x86)", "ProgramData", "SystemDrive",
                                       "PROCESSOR_ARCHITECTURE", "NUMBER_OF_PROCESSORS") if k in os.environ}
    for key in ("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "TMP", "TEMP", "TMPDIR",
                "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_RUNTIME_DIR"):
        dest = work / key
        dest.mkdir(mode=0o700)
        env[key] = str(dest)
    env.update(VD_SOURCE=str(src), PYTHONUTF8="1", PYTHONDONTWRITEBYTECODE="1",
               NO_PROXY="127.0.0.1,localhost", POWERSHELL_TELEMETRY_OPTOUT="1",
               DENO_NO_UPDATE_CHECK="1", DENO_DIR=str(work / "deno"))
    return env


def replay(args, work, evidence):
    src = work / "测试 app"
    commit = snapshot(args.ref, src)
    print("source", commit, "baseline", BASE, "harness", git("rev-parse", "HEAD").decode().strip())
    print("source directory (disposable)", src)
    print("host", sys.platform, platform.release(), platform.machine(), "Python", platform.python_version())
    if os.name == "nt":
        print("Windows build", sys.getwindowsversion().build)
    env = isolated_env(work, src)
    measure(src, work)
    python = [sys.executable, "-I", "-B", "-X", "utf8"]

    def run(cmd, timeout=90):
        result = subprocess.run(cmd, cwd=src, env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        print(result.stdout.decode("utf8", "replace").replace("\r\n", "\n").strip())
        check(result.returncode == 0, f"{cmd[-1]} failed ({result.returncode})")

    run(python + [HERE / "linux_rules.py"])
    node = shutil.which("node")
    check(node, "node required for extension tests only")
    run([node, "-v"])
    for suite in [ROOT / "tests/extensions.test.js", HERE / "extensions.test.js"]:
        run([node, suite])
    if os.name == "nt":
        from windows_entry import windows
        windows(args, work, src, env, evidence, run)
    elif sys.platform == "linux":
        # Separate interpreter to keep source constants and PATH hermetic.
        run(python + ["-m", "unittest", "discover", "-s", ROOT / "tests", "-p", "test_*.py", "-v"], 600)
    else:
        raise RuntimeError("Windows or Linux required")
    print("PASS selected checks, not release approval")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref", default="HEAD", help="trusted local Git revision, ignores uncommitted product edits")
    parser.add_argument("--tools", type=Path, help="Windows: copy only the five approved media executables")
    parser.add_argument("--desktop", action="store_true", help="also render real WinForms and WPF, requires --tools")
    parser.add_argument("--runs", type=int, choices=range(1, 31), default=3, metavar="1..30")
    args = parser.parse_args()
    if (args.desktop and not args.tools) or (args.tools and os.name != "nt"):
        parser.error("desktop requires --tools on Windows")
    evidence = HERE / "artifacts" / datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    evidence.mkdir(parents=True)
    print("evidence", evidence, flush=True)
    with (evidence / "replay.log").open("x", encoding="utf8", buffering=1) as log:
        class Mirror:
            def write(self, text):
                log.write(text)
                return sys.__stdout__.write(text)

            def flush(self):
                log.flush()
                sys.__stdout__.flush()

        with contextlib.redirect_stdout(Mirror()), tempfile.TemporaryDirectory(prefix="vd-p0-") as d:
            try:
                replay(args, Path(d).resolve(), evidence)
            except Exception as exc:
                print("FAIL", type(exc).__name__, str(exc))
                raise
