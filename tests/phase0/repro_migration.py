"""Known issues only. Remove old expectations when the separate safety fix lands."""
import sys
import tempfile
from unittest.mock import patch

import linux_rules as rules


def reproduce(app, root):
    old, new = root / "old", root / "new"
    old.mkdir()
    new.mkdir()
    for name in ("clip.mp4", "clip.desktop", "personal.doc"):
        (old / name).write_bytes(b"source")
    (new / "clip.mp4").write_bytes(b"existing")

    def confirm(prompt):
        if "[Y/n]" not in prompt or "3 " not in prompt:
            raise AssertionError("default or initial count changed")
        (old / "after-preview.bin").write_bytes(b"late")
        return ""

    state = dict(app.default_state(), DownloadDir=str(old))
    with patch.object(sys.stdin, "isatty", return_value=True), patch("builtins.input", side_effect=confirm) as ask:
        app.change_download_dir(state, str(new), interactive=True)
        ask.assert_called_once()
    for name, data in {"clip.mp4": b"existing", "clip (migrated_1).mp4": b"source",
                       "clip.desktop": b"source", "personal.doc": b"source",
                       "after-preview.bin": b"late"}.items():
        if (new / name).read_bytes() != data or (old / name).exists():
            raise AssertionError(name)
    print("REPRODUCED Linux code: default yes, unrelated file, rescan, detached link")

    # Place a competing file between name selection and commit without relying on timing.
    choose = app._unique_dest_path

    def race(path):
        candidate, renamed = choose(path)
        candidate.write_bytes(b"competing")
        return candidate, renamed

    (old / "race.mp4").write_bytes(b"new")
    with patch.object(app, "_unique_dest_path", side_effect=race):
        app.migrate_downloaded_files(old, new)
    if (new / "race.mp4").read_bytes() != b"new":
        raise AssertionError("race result changed")
    print("REPRODUCED Linux code: competing destination overwritten (injected interleaving)")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="vd-risk-") as folder:
        rules.isolate(folder)
        reproduce(rules.app, rules.home)
