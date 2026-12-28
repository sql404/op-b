#!/usr/bin/env bash
# Local/CI static validation for shell, Python, YAML and GitHub Actions.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

for command in bash sh python3 shellcheck actionlint; do
  command -v "${command}" >/dev/null 2>&1 || {
    echo "Missing static-check command: ${command}" >&2
    exit 1
  }
done

echo "Checking shell syntax..."
bash -n scripts/*.sh
if [ -f scripts/verify-device.sh ]; then
  sh -n scripts/verify-device.sh
fi
sh -n official-base-files/etc/uci-defaults/90-h5000m-base
sh -n official-base-files/usr/sbin/h5000m-online-upgrade
sh -n official-base-files/etc/init.d/hp-healthcheck
sh -n official-base-files/etc/homeproxy/scripts/hp-healthcheck.sh

echo "Running shellcheck..."
shellcheck_targets=(scripts/*.sh official-base-files/etc/uci-defaults/90-h5000m-base official-base-files/usr/sbin/h5000m-online-upgrade official-base-files/etc/init.d/hp-healthcheck official-base-files/etc/homeproxy/scripts/hp-healthcheck.sh)
if [ -f scripts/verify-device.sh ]; then
  shellcheck_targets+=(scripts/verify-device.sh)
fi
shellcheck -x -S warning "${shellcheck_targets[@]}"

echo "Checking LuCI upgrade metadata and JavaScript..."
python3 - <<'PY'
import json
import pathlib
import shutil
import subprocess

for path in (
    "official-base-files/usr/share/luci/menu.d/luci-app-h5000m-upgrade.json",
    "official-base-files/usr/share/rpcd/acl.d/luci-app-h5000m-upgrade.json",
):
    with open(path, encoding="utf-8") as handle:
        json.load(handle)
    print(f"JSON OK: {path}")

node = shutil.which("node")
if node:
    try:
        subprocess.run(
            [node, "--check", "official-base-files/www/luci-static/resources/view/h5000m-upgrade.js"],
            check=True,
        )
        print("JavaScript syntax OK: h5000m-upgrade.js")
    except OSError as error:
        print(f"JavaScript syntax check skipped: node runtime unavailable ({error})")
PY

echo "Checking Python syntax..."
python3 - <<'PY'
import pathlib
import py_compile
import tempfile

with tempfile.TemporaryDirectory() as temp_dir:
    for path in sorted(pathlib.Path("scripts").glob("*.py")):
        py_compile.compile(str(path), cfile=str(pathlib.Path(temp_dir) / (path.stem + ".pyc")), doraise=True)
        print(f"Python OK: {path}")
PY

echo "Running Python unit and consistency tests..."
if [ -f scripts/test-update-pins.py ]; then
  python3 scripts/test-update-pins.py
fi
if [ -f scripts/check-package-lists.py ]; then
  python3 scripts/check-package-lists.py
fi

echo "Validating workflow YAML..."
python3 - <<'PY'
import pathlib
import yaml

for path in sorted(pathlib.Path(".github/workflows").glob("*.yml")) + sorted(pathlib.Path("public-repo/workflows").glob("*.yml")):
    with path.open(encoding="utf-8") as handle:
        data = yaml.safe_load(handle)
    if not isinstance(data, dict) or "jobs" not in data:
        raise SystemExit(f"Invalid workflow YAML: {path}")
    print(f"YAML OK: {path}")
PY

echo "Running actionlint..."
actionlint
if [ -d public-repo/workflows ]; then
  actionlint public-repo/workflows/*.yml
fi

echo "All static checks passed."
