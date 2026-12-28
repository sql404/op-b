#!/usr/bin/env python3
"""Emit a compact CI failure annotation with relevant log lines.

Usage: python3 scripts/emit-ci-failure.py <glob> [<glob> ...]

The newest file is usually the tee'd script output; the newest
custom-packages-*.log contains the failing package's full build log. Error
lines from that build log are extracted so the annotation stays under the
GitHub annotation size limit while still showing the root cause.
"""
import glob
import os
import re
import sys

MAX_LINES = 8
MAX_LINE_LEN = 180
MAX_TEXT = 6000
ERROR_RE = re.compile(
    r"(error:|Error [0-9]|\*\*\*|No such file|not found|undefined reference|"
    r"multiple definition|cannot|can't|No rule to make|failed|FAILED|"
    r"Permission denied|fatal:|Hash mismatch|download failed|"
    r"missing|invalid|not a directory|unable|Stop\.)",
    re.IGNORECASE,
)
NOISE_RE = re.compile(
    r"(recursive dependency|config-package\.in|kbuild/kconfig|No change to \.config)",
    re.IGNORECASE,
)


def read_lines(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return handle.read().splitlines()
    except OSError:
        return []


def main():
    paths = []
    for pattern in sys.argv[1:]:
        paths.extend(glob.glob(os.path.expanduser(pattern)))
    files = [p for p in {os.path.abspath(x) for x in paths} if os.path.isfile(p)]
    if not files:
        print("::error title=CI failure diagnostics::No build log files were captured.")
        return 0
    files.sort(key=os.path.getmtime)
    parts = []
    newest = files[-1]
    newest_lines = read_lines(newest)
    parts.append(f"===== {newest} (last {MAX_LINES} lines) =====")
    parts.extend(line[:MAX_LINE_LEN] for line in newest_lines[-MAX_LINES:])

    build_logs = [
        p for p in files
        if (
            (os.path.basename(p).startswith("custom-packages-")
             and not p.endswith("custom-packages-feeds.log"))
            or os.path.basename(p) == "source-build.log"
        )
    ]
    if build_logs:
        build_log = max(build_logs, key=os.path.getmtime)
        if os.path.abspath(build_log) != os.path.abspath(newest):
            lines = read_lines(build_log)
            parts.append(f"===== {build_log} (last 24 raw lines) =====")
            parts.extend(line[:MAX_LINE_LEN] for line in lines[-24:])
            matches = [
                (idx, line) for idx, line in enumerate(lines, start=1)
                if ERROR_RE.search(line) and not NOISE_RE.search(line)
            ]
            parts.append(f"===== {build_log} (error matches) =====")
            if matches:
                for idx, line in matches[-30:]:
                    parts.append(f"{idx}: {line[:MAX_LINE_LEN]}")
            else:
                parts.append("(no error-pattern lines; tail follows)")

    text = "\n".join(parts)
    if len(text) > MAX_TEXT:
        text = text[-MAX_TEXT:]
    escaped = text.replace("%", "%25").replace("\r", "").replace("\n", "%0A")
    print("::error title=CI failure diagnostics::" + escaped)
    return 0


if __name__ == "__main__":
    sys.exit(main())
