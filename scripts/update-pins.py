#!/usr/bin/env python3
"""Refresh the reviewed third-party package pins.

Keeps the build deterministic (every build still verifies fixed commits and
SHA256 values) while making rolling updates a single command:

    python3 scripts/update-pins.py

The script updates configs/custom-packages.env and the sing-box package
Makefile, then prints the old/new values. It does not commit or build; run the
normal checks and a cloud build afterwards. Set GITHUB_TOKEN to avoid the
anonymous GitHub API rate limit.
"""
import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENV_FILE = os.path.join(ROOT, "configs", "custom-packages.env")
OFFICIAL_ENV_FILE = os.path.join(ROOT, "configs", "official-base.env")
SING_BOX_MAKEFILE = os.path.join(ROOT, "custom-feeds", "sing-box", "Makefile")
GITHUB_API = "https://api.github.com"
OPENWRT_RELEASES_URL = "https://downloads.openwrt.org"


def api_get(url):
    headers = {
        "User-Agent": "openwrt-pin-updater",
        "Accept": "application/vnd.github+json",
    }
    token = os.environ.get("GITHUB_TOKEN")
    if token:
        headers["Authorization"] = "Bearer " + token
    request = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.load(response)


def http_get_text(url):
    request = urllib.request.Request(url, headers={"User-Agent": "openwrt-pin-updater"})
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read().decode("utf-8")


def http_get_json(url):
    return json.loads(http_get_text(url))


def env_value(text, key):
    match = re.search(rf"^{re.escape(key)}=(.*)$", text, re.MULTILINE)
    if not match:
        raise RuntimeError(f"Missing {key} in environment file")
    return match.group(1).strip()


def env_enabled(name, default=True):
    raw = os.environ.get(name)
    if raw is None or not raw.strip():
        return default
    value = raw.strip().lower()
    if value in {"1", "true", "yes", "on"}:
        return True
    if value in {"0", "false", "no", "off"}:
        return False
    raise RuntimeError(f"Invalid boolean value for {name}: {raw!r}")


def branch_head(repo, branch):
    data = api_get(f"{GITHUB_API}/repos/{repo}/commits/{branch}")
    return data["sha"]


def latest_release(repo):
    return api_get(f"{GITHUB_API}/repos/{repo}/releases/latest")


def github_tag_commit(repo, tag):
    """Resolve a (possibly annotated) GitHub tag to its dereferenced commit."""
    ref = api_get(f"{GITHUB_API}/repos/{repo}/git/ref/tags/{urllib.parse.quote(tag, safe='')}")
    obj = ref.get("object") or {}
    for _ in range(5):
        if obj.get("type") == "commit":
            return obj["sha"]
        if obj.get("type") == "tag":
            tagged = api_get(f"{GITHUB_API}/repos/{repo}/git/tags/{obj['sha']}")
            obj = tagged.get("object") or {}
            continue
        break
    raise RuntimeError(f"Unable to dereference GitHub tag {repo} {tag}")


def parse_sha256sums(text):
    hashes = {}
    for line in text.splitlines():
        match = re.match(r"^([0-9a-f]{64})\s+\*?(.+?)\s*$", line)
        if match:
            hashes[match.group(2)] = match.group(1)
    return hashes


def latest_stable_openwrt_version():
    data = http_get_json(f"{OPENWRT_RELEASES_URL}/.versions.json")
    version = str(data.get("stable_version", "")).strip()
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise RuntimeError(f"Invalid OpenWrt stable version: {version!r}")
    return version


def openwrt_release_values(version):
    """Fetch and validate the official metadata for a new OpenWrt stable release."""
    target_url = f"{OPENWRT_RELEASES_URL}/releases/{version}/targets/mediatek/filogic"
    profiles = http_get_json(f"{target_url}/profiles.json")
    if profiles.get("version_number") != version:
        raise RuntimeError(f"OpenWrt profiles.json version mismatch for {version}")
    if profiles.get("target") != "mediatek/filogic":
        raise RuntimeError(f"Unexpected OpenWrt target in profiles.json: {profiles.get('target')}")
    if profiles.get("arch_packages") != "aarch64_cortex-a53":
        raise RuntimeError(f"Unexpected OpenWrt package architecture: {profiles.get('arch_packages')}")
    if "hiveton_h5000m" not in (profiles.get("profiles") or {}):
        raise RuntimeError(f"hiveton_h5000m profile is missing from OpenWrt {version}")
    revision = str(profiles.get("version_code", "")).strip()
    if not re.fullmatch(r"r\d+-[0-9a-f]+", revision):
        raise RuntimeError(f"Invalid OpenWrt revision: {revision!r}")
    kernel = profiles.get("linux_kernel") or {}
    kernel_version = str(kernel.get("version", "")).strip()
    kernel_abi = str(kernel.get("vermagic", "")).strip()
    if not re.fullmatch(r"\d+\.\d+\.\d+", kernel_version):
        raise RuntimeError(f"Invalid OpenWrt kernel version: {kernel_version!r}")
    if not re.fullmatch(r"[0-9a-f]{32}", kernel_abi):
        raise RuntimeError(f"Invalid OpenWrt kernel ABI: {kernel_abi!r}")

    hashes = parse_sha256sums(http_get_text(f"{target_url}/sha256sums"))
    imagebuilder = f"openwrt-imagebuilder-{version}-mediatek-filogic.Linux-x86_64.tar.zst"
    if imagebuilder not in hashes:
        raise RuntimeError(f"ImageBuilder checksum is missing for OpenWrt {version}")
    sdk_matches = sorted(
        name for name in hashes
        if name.startswith(f"openwrt-sdk-{version}-mediatek-filogic_")
        and name.endswith(".Linux-x86_64.tar.zst")
    )
    if len(sdk_matches) != 1:
        raise RuntimeError(f"Expected one SDK archive for OpenWrt {version}, found {len(sdk_matches)}")
    sdk_file = sdk_matches[0]

    source_tag = f"v{version}"
    source_commit = github_tag_commit("openwrt/openwrt", source_tag)
    parts = version.split(".")
    feed_branch = f"openwrt-{parts[0]}.{parts[1]}"
    official_values = {
        "OPENWRT_VERSION": version,
        "OPENWRT_REVISION": revision,
        "OPENWRT_BASE_URL": target_url,
        "IMAGEBUILDER_FILE": imagebuilder,
        "IMAGEBUILDER_SHA256": hashes[imagebuilder],
        "OPENWRT_KERNEL": kernel_version,
        "OPENWRT_KERNEL_ABI": kernel_abi,
        "OPENWRT_SOURCE_TAG": source_tag,
        "OPENWRT_SOURCE_COMMIT": source_commit,
    }
    custom_values = {
        "SDK_FILE": sdk_file,
        "SDK_URL": target_url,
        "SDK_SHA256": hashes[sdk_file],
        "OPENWRT_FEED_BRANCH": feed_branch,
        "OPENWRT_FEEDS_BASE_COMMIT": branch_head("openwrt/openwrt", feed_branch),
        "OPENWRT_FEEDS_PACKAGES_COMMIT": branch_head("openwrt/packages", feed_branch),
        "OPENWRT_FEEDS_LUCI_COMMIT": branch_head("openwrt/luci", feed_branch),
    }
    return official_values, custom_values


def asset_by_pattern(release, pattern, required=True):
    regex = re.compile(pattern)
    for asset in release.get("assets", []):
        if regex.match(asset["name"]):
            digest = asset.get("digest") or ""
            if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
                raise RuntimeError(
                    f"GitHub API returned no sha256 digest for {asset['name']}"
                )
            return asset["name"], asset["browser_download_url"], digest.split(":", 1)[1]
    if required:
        raise RuntimeError(f"No release asset matching {pattern} in {release.get('tag_name')}")
    return None


def easytier_core_version(release):
    """Return the latest EasyTier core version and verify its arm64 asset exists."""
    tag = str(release.get("tag_name", "")).strip()
    version = tag[1:] if tag.startswith("v") else tag
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise RuntimeError(f"Invalid EasyTier core release tag: {tag!r}")
    asset_by_pattern(
        release, rf"^easytier-linux-aarch64-v{re.escape(version)}\.zip$"
    )
    return version


def version_tuple(version):
    return tuple(int(part) for part in re.findall(r"\d+", version)[:3])


def plan_env_update(text, values):
    changes = []
    for key, value in values.items():
        pattern = re.compile(rf"^{re.escape(key)}=.*$", re.MULTILINE)
        if pattern.search(text):
            old = pattern.search(text).group(0)
            new = f"{key}={value}"
            if old != new:
                text = pattern.sub(new, text)
                changes.append((key, old.split("=", 1)[1], value))
        else:
            text = text.rstrip("\n") + f"\n{key}={value}\n"
            changes.append((key, "<unset>", value))
    return text, changes


def plan_sing_box_update(text, version, sha256):
    if not re.fullmatch(r"\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?", version):
        raise RuntimeError(f"Invalid sing-box version: {version}")
    if not re.fullmatch(r"[0-9a-f]{64}", sha256):
        raise RuntimeError("Invalid sing-box SHA256 value")
    changes = []
    for key, value in (("PKG_VERSION", version), ("PKG_HASH", sha256)):
        pattern = re.compile(rf"^{key}:=.*$", re.MULTILINE)
        if not pattern.search(text):
            raise RuntimeError(f"{key} not found in {SING_BOX_MAKEFILE}")
        old = pattern.search(text).group(0).split(":=", 1)[1]
        if old != value:
            text = pattern.sub(f"{key}:={value}", text)
            changes.append((key, old, value))
    return text, changes


def atomic_write(path, text):
    directory = os.path.dirname(os.path.abspath(path)) or "."
    fd, temporary = tempfile.mkstemp(prefix=".update-pins-", dir=directory, text=True)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(text)
        os.replace(temporary, path)
    except OSError:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def apply_updates(updates):
    """Apply (path, old_text, new_text) updates, restoring earlier files on error."""
    written = []
    try:
        for path, old_text, new_text in updates:
            if old_text == new_text:
                continue
            atomic_write(path, new_text)
            written.append((path, old_text))
    except OSError:
        for path, old_text in reversed(written):
            try:
                atomic_write(path, old_text)
            except OSError:
                pass
        raise


def update_env_values(values, path=ENV_FILE):
    with open(path, "r", encoding="utf-8") as handle:
        old_text = handle.read()
    new_text, changes = plan_env_update(old_text, values)
    if changes:
        atomic_write(path, new_text)
    return changes


def update_sing_box_makefile(version, sha256, path=SING_BOX_MAKEFILE):
    with open(path, "r", encoding="utf-8") as handle:
        old_text = handle.read()
    new_text, changes = plan_sing_box_update(old_text, version, sha256)
    if changes:
        atomic_write(path, new_text)
    return changes


def main():
    with open(ENV_FILE, "r", encoding="utf-8") as handle:
        env_old = handle.read()
    with open(OFFICIAL_ENV_FILE, "r", encoding="utf-8") as handle:
        official_old = handle.read()
    with open(SING_BOX_MAKEFILE, "r", encoding="utf-8") as handle:
        makefile_old = handle.read()

    update_openwrt = env_enabled("UPDATE_OPENWRT", True)
    update_plugins = env_enabled("UPDATE_PLUGINS", True)
    if not update_openwrt and not update_plugins:
        raise RuntimeError("Both UPDATE_OPENWRT and UPDATE_PLUGINS are disabled; nothing to update.")

    env_values = {}
    if update_plugins:
        min_sing_box = version_tuple(env_value(env_old, "SING_BOX_MIN_VERSION"))
        env_values.update({
            "QMODEM_COMMIT": branch_head("FUjr/QModem", "main"),
            "ARGON_COMMIT": branch_head("sbwml/luci-theme-argon", "openwrt-25.12"),
            "HOMEPROXY_COMMIT": branch_head("szwjp/luci-app-homeproxy", "main"),
            "FANCONTROL_COMMIT": branch_head("FAN789/luci-app-h5000m-fancontrol", "main"),
            "NETMODE_COMMIT": branch_head("FAN789/luci-app-h5000m-netmode", "main"),
        })

        # The source build follows the plugin main branch (needed for EasyTier
        # 2.7.x support) while pinning the latest EasyTier core release.
        env_values["EASYTIER_COMMIT"] = branch_head("EasyTier/luci-app-easytier", "main")
        env_values["EASYTIER_VERSION"] = easytier_core_version(
            latest_release("EasyTier/EasyTier")
        )

        # Legacy ImageBuilder metadata continues to follow plugin release zips.
        easytier = latest_release("EasyTier/luci-app-easytier")
        _, easytier_url, easytier_sha = asset_by_pattern(
            easytier, r"^EasyTier-v.+-aarch64_cortex-a53-SNAPSHOT\.zip$"
        )
        env_values["EASYTIER_RELEASE_URL"] = easytier_url
        env_values["EASYTIER_RELEASE_SHA256"] = easytier_sha

        sing_box = latest_release("SagerNet/sing-box")
        sing_box_version = sing_box["tag_name"].lstrip("v")
        if version_tuple(sing_box_version) < min_sing_box:
            raise RuntimeError(
                f"Latest sing-box {sing_box_version} is older than required {'.'.join(map(str, min_sing_box))}"
            )
        _, _, sing_box_sha = asset_by_pattern(
            sing_box, rf"^sing-box-{re.escape(sing_box_version)}-linux-arm64-musl\.tar\.gz$"
        )
        makefile_new, makefile_changes = plan_sing_box_update(
            makefile_old, sing_box_version, sing_box_sha
        )
    else:
        print("Plugin tracking disabled (UPDATE_PLUGINS=false); keeping plugin pins unchanged")
        makefile_new, makefile_changes = makefile_old, []

    official_values = {}
    if update_openwrt:
        current_openwrt = env_value(official_old, "OPENWRT_VERSION")
        stable_openwrt = latest_stable_openwrt_version()
        if version_tuple(stable_openwrt) > version_tuple(current_openwrt):
            official_values, openwrt_custom_values = openwrt_release_values(stable_openwrt)
            env_values.update(openwrt_custom_values)
            print(f"OpenWrt stable update detected: {current_openwrt} -> {stable_openwrt}")
        else:
            # Keep the official feeds on their reviewed stable-release snapshots between
            # OpenWrt releases. Pulling moving feed branch heads every week would
            # recompile large parts of the official package set and multiply CI time.
            print(f"OpenWrt stable baseline unchanged at {current_openwrt}; keeping pinned official feeds")
    else:
        print("OpenWrt tracking disabled (UPDATE_OPENWRT=false); keeping official baseline and feeds unchanged")

    official_new, official_changes = plan_env_update(official_old, official_values)
    env_new, env_changes = plan_env_update(env_old, env_values)
    changes = official_changes + env_changes + makefile_changes
    apply_updates([
        (OFFICIAL_ENV_FILE, official_old, official_new),
        (ENV_FILE, env_old, env_new),
        (SING_BOX_MAKEFILE, makefile_old, makefile_new),
    ])

    if not changes:
        print("Pins are already up to date.")
        return 0
    print("Updated pins:")
    for key, old, new in changes:
        print(f"  {key}: {old} -> {new}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (urllib.error.URLError, RuntimeError, OSError, ValueError) as error:
        print(f"update-pins failed: {error}", file=sys.stderr)
        sys.exit(1)
