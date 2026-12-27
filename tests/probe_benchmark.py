"""Run from the repository root, optionally with VD_SOURCE=/path/to/another/worktree."""
import os
import statistics
import sys
import time
from unittest.mock import patch

from test_media import Media, app

Media.setUpClass()
try:
    path = str(Media.clip)
    app.probe_video_info(path)
    samples = []
    with patch.object(app, "run_capture", wraps=app.run_capture) as run:
        for _ in range(9):
            start = time.perf_counter()
            result = app.probe_video_info(path)
            samples.append(round((time.perf_counter() - start) * 1000, 2))
    print(os.path.abspath(app.__file__), sys.version.split()[0], "result", result)
    print("runs", len(samples), "ffprobe calls", run.call_count, "median ms", statistics.median(samples), samples)
finally:
    Media.doClassCleanups()
