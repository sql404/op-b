#!/usr/bin/env bash
# Build H5000M firmware from pinned OpenWrt source, including the reviewed
# userspace-fan-control device-tree patch. Custom packages are compiled from
# their pinned feeds inside the same OpenWrt build tree.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../configs/official-base.env
source "${ROOT_DIR}/configs/official-base.env"
# shellcheck source=../configs/custom-packages.env
source "${ROOT_DIR}/configs/custom-packages.env"

# Private deployment configuration is intentionally not stored in the public
# source mirror. Require the builder to supply their own destination/update
# repositories before any clone, tool install, or compilation starts.
for required_config in H5000M_ARTIFACT_REPO H5000M_UPDATE_REPO; do
  if [ -z "${!required_config:-}" ]; then
    echo "Missing required private build configuration: ${required_config}" >&2
    echo "This is a source-only public mirror. Export your own values before building:" >&2
    echo "  export H5000M_ARTIFACT_REPO='<owner>/<private-release-repo>'" >&2
    echo "  export H5000M_UPDATE_REPO='<owner>/<private-release-repo>'" >&2
    exit 1
  fi
done
for configured_repo in H5000M_ARTIFACT_REPO H5000M_UPDATE_REPO; do
  repo_value="${!configured_repo}"
  if [[ ! "${repo_value}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || [[ "${repo_value}" == *..* ]]; then
    echo "Invalid ${configured_repo}: expected GitHub repository slug <owner>/<repo>" >&2
    exit 1
  fi
done
if [[ ! "${EASYTIER_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
  echo "Invalid or missing EASYTIER_VERSION in configs/custom-packages.env: ${EASYTIER_VERSION:-<unset>}" >&2
  exit 1
fi

CACHE_ROOT="${OPENWRT_LOCAL_CACHE:-${HOME}/cache}"
ARTIFACT_ROOT="${OPENWRT_LOCAL_ARTIFACTS:-${HOME}/artifacts}"
SOURCE_CACHE_ROOT="${CACHE_ROOT}/openwrt-source"
SOURCE_DIR="${SOURCE_CACHE_ROOT}/openwrt-${OPENWRT_SOURCE_COMMIT}"
CUSTOM_SRC_ROOT="${SOURCE_CACHE_ROOT}/custom-src"
LOCK_FILE="${CACHE_ROOT}/.source-firmware.lock"
LOG_FILE="${CACHE_ROOT}/source-build.log"
FEEDS_LOG="${CACHE_ROOT}/source-build-feeds.log"
CONFIG_LOG="${CACHE_ROOT}/source-build-config.log"
TARGET_DIR="${SOURCE_DIR}/bin/targets/${OPENWRT_TARGET}"
FINAL_DIR="${ARTIFACT_ROOT}/H5000M-source-firmware-${OPENWRT_VERSION}-${OPENWRT_REVISION}"
TEMP_DIR="${ARTIFACT_ROOT}/.H5000M-source-firmware-${OPENWRT_VERSION}-${OPENWRT_REVISION}.tmp"
SOURCE_TEMP="${SOURCE_DIR}.cloning"
VERIFY_DIR=""

# Selectable major plugin groups. Defaults preserve the reviewed full firmware:
# every group is enabled unless the workflow/variables turn it off explicitly.
ARGON_PACKAGES=(luci-theme-argon luci-app-argon-config luci-i18n-argon-config-zh-cn)
HOMEPROXY_PACKAGES=(sing-box luci-app-homeproxy luci-i18n-homeproxy-zh-cn)
EASYTIER_PACKAGES=(easytier luci-app-easytier luci-i18n-easytier-zh-cn)
QMODEM_PACKAGES=(
  qmodem qmodem-settings qmodem-smsd sms-forwarder-next sms-tool_q modem_scan
  libqmodem-sms qmodem-seal quectel-CM-5G-M tom_modem ubus-at-daemon ndisc6
  luci-app-qmodem-next luci-i18n-qmodem-next-zh-cn
)
FANCONTROL_PACKAGES=(luci-app-h5000m-fancontrol luci-i18n-h5000m-fancontrol-zh-cn)
NETMODE_PACKAGES=(luci-app-h5000m-netmode luci-i18n-h5000m-netmode-zh-cn)
CPUFREQ_PACKAGES=(cpufreq luci-app-cpufreq luci-i18n-cpufreq-zh-cn)

normalize_feature_flag() {
  local name="$1" raw="${!1:-true}"
  case "${raw,,}" in
    1|true|yes|on) printf -v "${name}" 'true' ;;
    0|false|no|off) printf -v "${name}" 'false' ;;
    *)
      echo "Invalid boolean for ${name}: ${raw}" >&2
      exit 1
      ;;
  esac
}
for feature_flag in ENABLE_ARGON ENABLE_HOMEPROXY ENABLE_EASYTIER ENABLE_QMODEM \
  ENABLE_FANCONTROL ENABLE_NETMODE ENABLE_CPUFREQ; do
  normalize_feature_flag "${feature_flag}"
done
feature_on() {
  [ "${!1}" = 'true' ]
}
excluded_packages=()
feature_on ENABLE_ARGON || excluded_packages+=("${ARGON_PACKAGES[@]}")
feature_on ENABLE_HOMEPROXY || excluded_packages+=("${HOMEPROXY_PACKAGES[@]}")
feature_on ENABLE_EASYTIER || excluded_packages+=("${EASYTIER_PACKAGES[@]}")
feature_on ENABLE_QMODEM || excluded_packages+=("${QMODEM_PACKAGES[@]}")
feature_on ENABLE_FANCONTROL || excluded_packages+=("${FANCONTROL_PACKAGES[@]}")
feature_on ENABLE_NETMODE || excluded_packages+=("${NETMODE_PACKAGES[@]}")
feature_on ENABLE_CPUFREQ || excluded_packages+=("${CPUFREQ_PACKAGES[@]}")
excluded_packages_string="${excluded_packages[*]:-}"
FEATURE_SELECTION="argon=${ENABLE_ARGON},homeproxy=${ENABLE_HOMEPROXY},easytier=${ENABLE_EASYTIER},qmodem=${ENABLE_QMODEM},fancontrol=${ENABLE_FANCONTROL},netmode=${ENABLE_NETMODE},cpufreq=${ENABLE_CPUFREQ}"

BUILD_JOBS="${BUILD_JOBS:-$(nproc)}"
case "${BUILD_JOBS}" in
  ''|*[!0-9]*)
    echo "Invalid BUILD_JOBS: ${BUILD_JOBS}" >&2
    exit 1
    ;;
esac
[ "${BUILD_JOBS}" -ge 1 ] || {
  echo "BUILD_JOBS must be >= 1" >&2
  exit 1
}
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-2G}"
echo "Plugin features: ${FEATURE_SELECTION}"
echo "Parallel build jobs: ${BUILD_JOBS} (nproc $(nproc)); ccache enabled, max ${CCACHE_MAXSIZE}"

cleanup() {
  rm -rf "${SOURCE_TEMP}" "${VERIFY_DIR:-}" 2>/dev/null || true
}
trap cleanup EXIT

for command in git make patch sha256sum tar strings unsquashfs python3 dtc flock cmp diff nproc ccache; do
  command -v "${command}" >/dev/null 2>&1 || {
    echo "Missing required command: ${command}" >&2
    exit 1
  }
done

mkdir -p "${CACHE_ROOT}" "${SOURCE_CACHE_ROOT}" "${CUSTOM_SRC_ROOT}" "${ARTIFACT_ROOT}"
exec 9>"${LOCK_FILE}"
flock -n 9 || {
  echo "Another source-firmware build is already running." >&2
  exit 1
}

"${ROOT_DIR}/scripts/check-main-package.sh"

if [ -d "${SOURCE_DIR}/.git" ]; then
  actual_source="$(git -C "${SOURCE_DIR}" rev-parse HEAD 2>/dev/null || true)"
  if [ "${actual_source}" != "${OPENWRT_SOURCE_COMMIT}" ]; then
    echo "Cached source commit mismatch (${actual_source}); removing stale tree." >&2
    rm -rf "${SOURCE_DIR}"
  fi
fi
if [ ! -d "${SOURCE_DIR}/.git" ]; then
  echo "Cloning pinned OpenWrt source ${OPENWRT_SOURCE_TAG}..."
  rm -rf "${SOURCE_TEMP}"
  mkdir -p "$(dirname "${SOURCE_DIR}")"
  git clone --depth 1 --branch "${OPENWRT_SOURCE_TAG}" \
    "${OPENWRT_SOURCE_REPO}" "${SOURCE_TEMP}"
  actual_source="$(git -C "${SOURCE_TEMP}" rev-parse HEAD)"
  if [ "${actual_source}" != "${OPENWRT_SOURCE_COMMIT}" ]; then
    git -C "${SOURCE_TEMP}" fetch --depth 1 origin "${OPENWRT_SOURCE_COMMIT}"
    git -C "${SOURCE_TEMP}" checkout -q --detach FETCH_HEAD
    actual_source="$(git -C "${SOURCE_TEMP}" rev-parse HEAD)"
  fi
  [ "${actual_source}" = "${OPENWRT_SOURCE_COMMIT}" ] || {
    echo "OpenWrt source commit mismatch: got ${actual_source}, expected ${OPENWRT_SOURCE_COMMIT}" >&2
    exit 1
  }
  mv "${SOURCE_TEMP}" "${SOURCE_DIR}"
fi
echo "Using OpenWrt source ${OPENWRT_SOURCE_TAG} @ ${OPENWRT_SOURCE_COMMIT}"

# Apply reviewed source patches. If the cached tree already has the full
# series applied, leave file timestamps untouched for incremental builds.
# Disabling fancontrol must restore the original kernel cooling maps; userspace
# fan control is the only owner once the patch is applied.
mapfile -t available_source_patches < <(find "${ROOT_DIR}/patches/openwrt" -maxdepth 1 -type f -name '*.patch' | sort)
[ "${#available_source_patches[@]}" -gt 0 ] || {
  echo "No OpenWrt source patches found under patches/openwrt" >&2
  exit 1
}
h5000m_dts="${SOURCE_DIR}/target/linux/mediatek/dts/mt7987a-hiveton-h5000m.dts"
if feature_on ENABLE_FANCONTROL; then
  source_patches=("${available_source_patches[@]}")
  patches_applied=1
  for source_patch in "${source_patches[@]}"; do
    if ! git -C "${SOURCE_DIR}" apply --reverse --check "${source_patch}" >/dev/null 2>&1; then
      patches_applied=0
    fi
  done
  if [ "${patches_applied}" -eq 1 ]; then
    echo "OpenWrt source patches already applied"
  else
    mapfile -t source_patch_targets < <(sed -n 's#^+++ b/##p' "${source_patches[@]}" | sort -u)
    [ "${#source_patch_targets[@]}" -gt 0 ] || {
      echo "Could not determine source patch targets" >&2
      exit 1
    }
    git -C "${SOURCE_DIR}" checkout -- "${source_patch_targets[@]}"
    for source_patch in "${source_patches[@]}"; do
      echo "Applying OpenWrt source patch $(basename "${source_patch}")"
      git -C "${SOURCE_DIR}" apply "${source_patch}"
    done
  fi
  grep -Fq '&{/thermal-zones/cpu-thermal/cooling-maps}' "${h5000m_dts}"
  for cooling_node in cpu-active-high cpu-active-low cpu-passive; do
    grep -Fq "/delete-node/ ${cooling_node};" "${h5000m_dts}" || {
      echo "Fan cooling-map removal is missing from DTS: ${cooling_node}" >&2
      exit 1
    }
  done
else
  source_patches=()
  for source_patch in "${available_source_patches[@]}"; do
    if git -C "${SOURCE_DIR}" apply --reverse --check "${source_patch}" >/dev/null 2>&1; then
      echo "Reverting OpenWrt source patch because fancontrol is disabled: $(basename "${source_patch}")"
      git -C "${SOURCE_DIR}" apply --reverse "${source_patch}"
    elif ! git -C "${SOURCE_DIR}" apply --check "${source_patch}" >/dev/null 2>&1; then
      echo "OpenWrt source patch is neither cleanly applied nor unapplied: $(basename "${source_patch}")" >&2
      exit 1
    fi
  done
  if ! git -C "${SOURCE_DIR}" diff --quiet -- 'target/linux/mediatek/dts/mt7987a-hiveton-h5000m.dts'; then
    echo "H5000M DTS is still modified while fancontrol is disabled." >&2
    exit 1
  fi
  for cooling_node in cpu-active-high cpu-active-low cpu-passive; do
    if grep -Fq "/delete-node/ ${cooling_node};" "${h5000m_dts}"; then
      echo "Original kernel fan cooling node was not restored while fancontrol is disabled: ${cooling_node}" >&2
      exit 1
    fi
  done
  echo "Fancontrol disabled: kernel cooling maps retained in H5000M DTS"
fi
source_patch_names=()
for source_patch in "${source_patches[@]}"; do
  source_patch_names+=("$(basename "${source_patch}")")
done
if [ "${#source_patch_names[@]}" -gt 0 ]; then
  SOURCE_PATCH_NAMES="$(IFS=,; printf '%s' "${source_patch_names[*]}")"
  SOURCE_PATCH_SHA256="$(cat "${source_patches[@]}" | sha256sum | awk '{print $1}')"
else
  SOURCE_PATCH_NAMES="none"
  SOURCE_PATCH_SHA256="none"
fi
if feature_on ENABLE_FANCONTROL; then
  echo "Verified userspace fan-control DTS patch ${SOURCE_PATCH_NAMES}"
else
  echo "Verified fancontrol disabled with kernel fan cooling maps retained"
fi

clone_pinned_source() {
  local repo="$1" commit="$2" dir="$3"
  if [ -d "${dir}/.git" ] && [ "$(git -C "${dir}" rev-parse HEAD 2>/dev/null || true)" = "${commit}" ]; then
    echo "Using pinned source ${repo##*/} @ ${commit}"
    return 0
  fi
  rm -rf "${dir}"
  mkdir -p "${dir}"
  git -C "${dir}" init -q
  git -C "${dir}" remote add origin "${repo}"
  if ! git -C "${dir}" fetch --depth 1 origin "${commit}" >/dev/null 2>&1; then
    git -C "${dir}" fetch --filter=blob:none origin "${commit}"
  fi
  git -C "${dir}" checkout -q --detach FETCH_HEAD
  [ "$(git -C "${dir}" rev-parse HEAD)" = "${commit}" ] || {
    echo "Pinned commit mismatch for ${repo}" >&2
    exit 1
  }
}

clone_pinned_source "${QMODEM_REPO}" "${QMODEM_COMMIT}" "${CUSTOM_SRC_ROOT}/QModem"
clone_pinned_source "${ARGON_REPO}" "${ARGON_COMMIT}" "${CUSTOM_SRC_ROOT}/luci-theme-argon"
clone_pinned_source "${HOMEPROXY_REPO}" "${HOMEPROXY_COMMIT}" \
  "${CUSTOM_SRC_ROOT}/homeproxy-feed/luci-app-homeproxy"
homeproxy_patch_dir="${ROOT_DIR}/patches/homeproxy"
mapfile -t homeproxy_patches < <(find "${homeproxy_patch_dir}" -maxdepth 1 -type f -name '*.patch' | sort)
[ "${#homeproxy_patches[@]}" -gt 0 ] || {
  echo "No HomeProxy reliability patches found under patches/homeproxy" >&2
  exit 1
}
for homeproxy_patch in "${homeproxy_patches[@]}"; do
  if git -C "${CUSTOM_SRC_ROOT}/homeproxy-feed/luci-app-homeproxy" apply --reverse --check "${homeproxy_patch}" >/dev/null 2>&1; then
    echo "HomeProxy patch already applied: $(basename "${homeproxy_patch}")"
  else
    git -C "${CUSTOM_SRC_ROOT}/homeproxy-feed/luci-app-homeproxy" apply "${homeproxy_patch}" || {
      echo "Failed to apply HomeProxy patch: $(basename "${homeproxy_patch}")" >&2
      exit 1
    }
    echo "Applied HomeProxy patch $(basename "${homeproxy_patch}")"
  fi
done
homeproxy_patch_hash="$(cat "${homeproxy_patches[@]}" | sha256sum | awk '{print $1}')"
clone_pinned_source "${FANCONTROL_REPO}" "${FANCONTROL_COMMIT}" \
  "${CUSTOM_SRC_ROOT}/fancontrol-feed/luci-app-h5000m-fancontrol"
clone_pinned_source "${NETMODE_REPO}" "${NETMODE_COMMIT}" \
  "${CUSTOM_SRC_ROOT}/netmode-feed/luci-app-h5000m-netmode"
clone_pinned_source "${EASYTIER_REPO}" "${EASYTIER_COMMIT}" "${CUSTOM_SRC_ROOT}/easytier-feed"
easytier_version_file="${CUSTOM_SRC_ROOT}/easytier-feed/version.mk"
[ -f "${easytier_version_file}" ] || {
  echo "EasyTier plugin source is missing version.mk: ${easytier_version_file}" >&2
  exit 1
}
if grep -q '^EASYTIER_VERSION=' "${easytier_version_file}"; then
  sed -i -E "s/^EASYTIER_VERSION=.*/EASYTIER_VERSION=${EASYTIER_VERSION}/" "${easytier_version_file}"
else
  printf 'EASYTIER_VERSION=%s\n' "${EASYTIER_VERSION}" >> "${easytier_version_file}"
fi
grep -Fqx "EASYTIER_VERSION=${EASYTIER_VERSION}" "${easytier_version_file}" || {
  echo "Failed to pin EasyTier core version ${EASYTIER_VERSION} in ${easytier_version_file}" >&2
  exit 1
}
easytier_patch_dir="${ROOT_DIR}/patches/easytier"
mapfile -t easytier_patches < <(find "${easytier_patch_dir}" -maxdepth 1 -type f -name '*.patch' | sort)
[ "${#easytier_patches[@]}" -gt 0 ] || {
  echo "No EasyTier package patches found under patches/easytier" >&2
  exit 1
}
for easytier_patch in "${easytier_patches[@]}"; do
  if git -C "${CUSTOM_SRC_ROOT}/easytier-feed" apply --reverse --check "${easytier_patch}" >/dev/null 2>&1; then
    echo "EasyTier patch already applied: $(basename "${easytier_patch}")"
  else
    git -C "${CUSTOM_SRC_ROOT}/easytier-feed" apply "${easytier_patch}" || {
      echo "Failed to apply EasyTier patch: $(basename "${easytier_patch}")" >&2
      exit 1
    }
    echo "Applied EasyTier patch $(basename "${easytier_patch}")"
  fi
done
easytier_patch_hash="$(cat "${easytier_patches[@]}" | sha256sum | awk '{print $1}')"
echo "EasyTier plugin commit ${EASYTIER_COMMIT} with core version ${EASYTIER_VERSION}"

cat > "${SOURCE_DIR}/feeds.conf.new" <<EOF
src-git packages https://github.com/openwrt/packages.git^${OPENWRT_FEEDS_PACKAGES_COMMIT}
src-git luci https://github.com/openwrt/luci.git^${OPENWRT_FEEDS_LUCI_COMMIT}
src-link qmodem ${CUSTOM_SRC_ROOT}/QModem
src-link argon ${CUSTOM_SRC_ROOT}/luci-theme-argon
src-link homeproxy ${CUSTOM_SRC_ROOT}/homeproxy-feed
src-link fancontrol ${CUSTOM_SRC_ROOT}/fancontrol-feed
src-link netmode ${CUSTOM_SRC_ROOT}/netmode-feed
src-link easytier ${CUSTOM_SRC_ROOT}/easytier-feed
src-link emortal ${ROOT_DIR}/custom-feeds/emortal
EOF
feeds_conf_changed=0
if cmp -s "${SOURCE_DIR}/feeds.conf.new" "${SOURCE_DIR}/feeds.conf"; then
  rm -f "${SOURCE_DIR}/feeds.conf.new"
else
  mv "${SOURCE_DIR}/feeds.conf.new" "${SOURCE_DIR}/feeds.conf"
  feeds_conf_changed=1
fi

feeds_need_update=0
for feed_expected in \
  "packages=${OPENWRT_FEEDS_PACKAGES_COMMIT}" \
  "luci=${OPENWRT_FEEDS_LUCI_COMMIT}"; do
  feed="${feed_expected%%=*}"
  expected="${feed_expected#*=}"
  actual="$(git -C "${SOURCE_DIR}/feeds/${feed}" rev-parse HEAD 2>/dev/null || true)"
  if [ "${actual}" != "${expected}" ]; then
    feeds_need_update=1
  fi
done
if [ "${feeds_conf_changed}" -eq 1 ] || [ "${feeds_need_update}" -eq 1 ]; then
  if [ "${feeds_need_update}" -eq 1 ]; then
    rm -rf "${SOURCE_DIR}/feeds/packages" "${SOURCE_DIR}/feeds/luci"
  fi
  echo "Updating pinned OpenWrt source feeds..."
  if ! (cd "${SOURCE_DIR}" && ./scripts/feeds update -a) >"${FEEDS_LOG}" 2>&1; then
    tail -n 100 "${FEEDS_LOG}" >&2
    exit 1
  fi
  for feed_expected in \
    "packages=${OPENWRT_FEEDS_PACKAGES_COMMIT}" \
    "luci=${OPENWRT_FEEDS_LUCI_COMMIT}"; do
    feed="${feed_expected%%=*}"
    expected="${feed_expected#*=}"
    actual="$(git -C "${SOURCE_DIR}/feeds/${feed}" rev-parse HEAD 2>/dev/null || true)"
    [ "${actual}" = "${expected}" ] || {
      echo "Feed ${feed} commit mismatch: got ${actual}, expected ${expected}" >&2
      exit 1
    }
  done
fi
echo "Pinned OpenWrt feeds verified (packages/luci)"

# Keep the pinned feed's host Python from running the privileged PGO test
# suite; this speeds up fresh source builds and works in restricted runners.
feed_patch_dir="${ROOT_DIR}/patches/openwrt-feeds"
mapfile -t feed_patches < <(find "${feed_patch_dir}" -maxdepth 1 -type f -name '*.patch' | sort)
for feed_patch in "${feed_patches[@]}"; do
  if git -C "${SOURCE_DIR}/feeds/packages" apply --reverse --check "${feed_patch}" >/dev/null 2>&1; then
    echo "Feed patch already applied: $(basename "${feed_patch}")"
  else
    mapfile -t feed_patch_targets < <(sed -n 's#^+++ b/##p' "${feed_patch}" | sort -u)
    [ "${#feed_patch_targets[@]}" -gt 0 ] || {
      echo "Could not determine feed patch targets for $(basename "${feed_patch}")" >&2
      exit 1
    }
    git -C "${SOURCE_DIR}/feeds/packages" checkout -- "${feed_patch_targets[@]}"
    git -C "${SOURCE_DIR}/feeds/packages" apply "${feed_patch}"
    echo "Applied feed patch $(basename "${feed_patch}")"
  fi
done

[ -d "${SOURCE_DIR}/feeds/packages/net/sing-box" ] || {
  echo "Official packages feed is missing net/sing-box." >&2
  exit 1
}
if ! diff -qr "${ROOT_DIR}/custom-feeds/sing-box" "${SOURCE_DIR}/feeds/packages/net/sing-box" >/dev/null 2>&1; then
  rm -rf "${SOURCE_DIR}/feeds/packages/net/sing-box"
  cp -a "${ROOT_DIR}/custom-feeds/sing-box" "${SOURCE_DIR}/feeds/packages/net/sing-box"
fi
feeds_install_hash="$({
  cat "${SOURCE_DIR}/feeds.conf"
  printf '%s\n' \
    "${OPENWRT_FEEDS_PACKAGES_COMMIT}" "${OPENWRT_FEEDS_LUCI_COMMIT}" \
    "${QMODEM_COMMIT}" "${ARGON_COMMIT}" "${HOMEPROXY_COMMIT}" \
    "${FANCONTROL_COMMIT}" "${NETMODE_COMMIT}" "${EASYTIER_COMMIT}" "${EASYTIER_VERSION}" \
    "${homeproxy_patch_hash}" "${easytier_patch_hash}"
} | sha256sum | awk '{print $1}')"
feeds_install_marker="${SOURCE_DIR}/.h5000m-feeds-installed.sha256"
if [ ! -f "${feeds_install_marker}" ] || \
   [ "$(cat "${feeds_install_marker}")" != "${feeds_install_hash}" ] || \
   [ ! -e "${SOURCE_DIR}/package/feeds/packages" ] || \
   [ ! -e "${SOURCE_DIR}/package/feeds/luci" ]; then
  echo "Installing OpenWrt feeds..."
  if ! (cd "${SOURCE_DIR}" && ./scripts/feeds install -a) >>"${FEEDS_LOG}" 2>&1; then
    tail -n 100 "${FEEDS_LOG}" >&2
    exit 1
  fi
  echo "${feeds_install_hash}" > "${feeds_install_marker}"
else
  echo "OpenWrt feed links already installed (unchanged)"
fi

rm -rf "${SOURCE_DIR}/files"
cp -a "${ROOT_DIR}/official-base-files" "${SOURCE_DIR}/files"
chmod 0644 \
  "${SOURCE_DIR}/files/etc/apk/keys/h5000m-plugins.pem" \
  "${SOURCE_DIR}/files/etc/sysctl.d/99-h5000m-network.conf" \
  "${SOURCE_DIR}/files/lib/upgrade/keep.d/h5000m-base"
chmod 0755 "${SOURCE_DIR}/files/etc/uci-defaults/90-h5000m-base"
chmod 0755 "${SOURCE_DIR}/files/usr/sbin/h5000m-online-upgrade"
chmod 0755 \
  "${SOURCE_DIR}/files/etc/init.d/hp-healthcheck" \
  "${SOURCE_DIR}/files/etc/homeproxy/scripts/hp-healthcheck.sh"
chmod 0644 \
  "${SOURCE_DIR}/files/www/luci-static/resources/view/h5000m-upgrade.js" \
  "${SOURCE_DIR}/files/usr/share/luci/menu.d/luci-app-h5000m-upgrade.json" \
  "${SOURCE_DIR}/files/usr/share/rpcd/acl.d/luci-app-h5000m-upgrade.json"
build_commit="$(git -C "${ROOT_DIR}" rev-parse --short=7 HEAD 2>/dev/null || printf 'local')"
H5000M_RELEASE_ID="openwrt-${OPENWRT_VERSION}-${OPENWRT_REVISION}-${build_commit}"
printf '%s\n' "${H5000M_RELEASE_ID}" > "${SOURCE_DIR}/files/etc/h5000m-release-id"
chmod 0644 "${SOURCE_DIR}/files/etc/h5000m-release-id"
printf '%s\n' "${FEATURE_SELECTION}" > "${SOURCE_DIR}/files/etc/h5000m-features"
chmod 0644 "${SOURCE_DIR}/files/etc/h5000m-features"
printf '%s\n' "${H5000M_UPDATE_REPO}" > "${SOURCE_DIR}/files/etc/h5000m-update-repo"
chmod 0644 "${SOURCE_DIR}/files/etc/h5000m-update-repo"
if ! feature_on ENABLE_ARGON; then
  sed -i "/luci\.main\.mediaurlbase='\/luci-static\/argon'/d" \
    "${SOURCE_DIR}/files/etc/uci-defaults/90-h5000m-base"
fi
if ! feature_on ENABLE_HOMEPROXY; then
  rm -f "${SOURCE_DIR}/files/etc/init.d/hp-healthcheck" \
    "${SOURCE_DIR}/files/etc/homeproxy/scripts/hp-healthcheck.sh"
fi

seed_file="${SOURCE_DIR}/.h5000m-seed"
{
  awk -v easytier="${ENABLE_EASYTIER}" -v qmodem="${ENABLE_QMODEM}" '
    (easytier == "false" && /^CONFIG_EASYTIER_/) { next }
    (qmodem == "false" && /^CONFIG_PACKAGE_(qmodem_INCLUDE_|qmodem_USE_|tom_modem_)/) { next }
    { print }
  ' "${ROOT_DIR}/configs/source-build.seed"
  echo
  awk -v excluded_list="${excluded_packages_string}" '
    BEGIN {
      count=split(excluded_list, parts, /[[:space:]]+/)
      for (i=1; i<=count; i++) if (parts[i] != "") skip[parts[i]]=1
    }
    !/^[[:space:]]*(#|$)/ {
      line=$1
      pkg=line
      if (line ~ /^-/) pkg=substr(line,2)
      if (pkg in skip) next
      if (line ~ /^-/) print "# CONFIG_PACKAGE_" pkg " is not set"
      else print "CONFIG_PACKAGE_" line "=y"
    }
  ' "${ROOT_DIR}/configs/official-base.packages"
} > "${seed_file}"
seed_hash="$({
  cat "${seed_file}"
  printf '%s\n' \
    "${OPENWRT_SOURCE_COMMIT}" "${SOURCE_PATCH_SHA256}" \
    "${OPENWRT_FEEDS_PACKAGES_COMMIT}" "${OPENWRT_FEEDS_LUCI_COMMIT}" \
    "${QMODEM_COMMIT}" "${ARGON_COMMIT}" "${HOMEPROXY_COMMIT}" \
    "${FANCONTROL_COMMIT}" "${NETMODE_COMMIT}" "${EASYTIER_COMMIT}" "${EASYTIER_VERSION}" \
    "${homeproxy_patch_hash}" "${easytier_patch_hash}"
  printf 'features=%s\n' "${FEATURE_SELECTION}"
} | sha256sum | awk '{print $1}')"
seed_marker="${SOURCE_DIR}/.h5000m-seed.sha256"
if [ ! -f "${SOURCE_DIR}/.config" ] || [ ! -f "${seed_marker}" ] || [ "$(cat "${seed_marker}")" != "${seed_hash}" ]; then
  cp "${seed_file}" "${SOURCE_DIR}/.config"
  echo "Generating OpenWrt source build configuration..."
  if ! (cd "${SOURCE_DIR}" && make defconfig) >"${CONFIG_LOG}" 2>&1; then
    tail -n 120 "${CONFIG_LOG}" >&2
    exit 1
  fi
  echo "${seed_hash}" > "${seed_marker}"
else
  echo "Reusing generated OpenWrt source configuration (seed unchanged)"
fi
rm -f "${seed_file}"

mapfile -t enabled_required_packages < <(awk -v excluded_list="${excluded_packages_string}" '
  BEGIN {
    count=split(excluded_list, parts, /[[:space:]]+/)
    for (i=1; i<=count; i++) if (parts[i] != "") skip[parts[i]]=1
  }
  !/^[[:space:]]*(#|$)/ && $1 !~ /^-/ { if (!($1 in skip)) print $1 }
' "${ROOT_DIR}/configs/official-base.packages")
while IFS= read -r package; do
  grep -Fqx "CONFIG_PACKAGE_${package}=y" "${SOURCE_DIR}/.config" || {
    echo "Required package config symbol was not selected as built-in: ${package}" >&2
    exit 1
  }
done < <(printf '%s\n' "${enabled_required_packages[@]}")
for package in "${excluded_packages[@]}"; do
  if grep -Fqx "CONFIG_PACKAGE_${package}=y" "${SOURCE_DIR}/.config"; then
    echo "Plugin feature switch failed to exclude package: ${package}" >&2
    exit 1
  fi
done
grep -Fqx 'CONFIG_TARGET_PROFILE="DEVICE_hiveton_h5000m"' "${SOURCE_DIR}/.config"
grep -Fqx 'CONFIG_TARGET_mediatek_filogic_DEVICE_hiveton_h5000m=y' "${SOURCE_DIR}/.config"
grep -Fqx 'CONFIG_USE_APK=y' "${SOURCE_DIR}/.config"
grep -Fqx 'CONFIG_JSON_OVERVIEW_IMAGE_INFO=y' "${SOURCE_DIR}/.config"
grep -Fqx 'CONFIG_DEVEL=y' "${SOURCE_DIR}/.config"
grep -Fqx 'CONFIG_AUTOREMOVE=y' "${SOURCE_DIR}/.config"
grep -Fqx 'CONFIG_CCACHE=y' "${SOURCE_DIR}/.config"
for local_feed in argon easytier emortal fancontrol homeproxy netmode qmodem; do
  grep -Fqx "CONFIG_FEED_${local_feed}=m" "${SOURCE_DIR}/.config" || {
    echo "Local feed ${local_feed} must stay commented out of remote APK repositories (CONFIG_FEED_${local_feed}=m)." >&2
    exit 1
  }
done
echo "Required package config symbols verified"

if [ "$(id -u)" -eq 0 ]; then
  # OpenWrt's host tools otherwise refuse configure as root (e.g. in a container).
  export FORCE_UNSAFE_CONFIGURE=1
fi
echo "Building OpenWrt source firmware (clean builds can take several hours)..."
if ! (cd "${SOURCE_DIR}" && make -j"${BUILD_JOBS}" world) >"${LOG_FILE}" 2>&1; then
  tail -n 200 "${LOG_FILE}" >&2
  echo "OpenWrt source build failed. Full log: ${LOG_FILE}" >&2
  exit 1
fi
echo "OpenWrt source build completed"

[ -d "${TARGET_DIR}" ] || {
  echo "Missing target output directory: ${TARGET_DIR}" >&2
  exit 1
}
if [ ! -s "${TARGET_DIR}/profiles.json" ]; then
  if ! (cd "${SOURCE_DIR}" && make json_overview_image_info) >>"${LOG_FILE}" 2>&1; then
    tail -n 100 "${LOG_FILE}" >&2
    exit 1
  fi
fi
profiles_json="${TARGET_DIR}/profiles.json"
test -s "${profiles_json}"

mapfile -t sysupgrade_candidates < <(find "${TARGET_DIR}" -maxdepth 1 -type f \
  -name 'openwrt-*-hiveton_h5000m-squashfs-sysupgrade.bin' -size +0c -print | sort)
[ "${#sysupgrade_candidates[@]}" -eq 1 ] || {
  echo "Expected exactly one H5000M sysupgrade image, found ${#sysupgrade_candidates[@]}" >&2
  printf '%s\n' "${sysupgrade_candidates[@]}" >&2 || true
  exit 1
}
sysupgrade="${sysupgrade_candidates[0]}"
mapfile -t manifest_candidates < <(find "${TARGET_DIR}" -maxdepth 1 -type f \
  -name 'openwrt-*-hiveton_h5000m.manifest' -size +0c -print | sort)
[ "${#manifest_candidates[@]}" -eq 1 ] || {
  echo "Expected exactly one H5000M package manifest, found ${#manifest_candidates[@]}" >&2
  printf '%s\n' "${manifest_candidates[@]}" >&2 || true
  exit 1
}
manifest_source="${manifest_candidates[0]}"

rm -rf "${TEMP_DIR}"
mkdir -p "${TEMP_DIR}"
cp "${sysupgrade}" "${TEMP_DIR}/"
cp "${profiles_json}" "${TEMP_DIR}/"
cp "${ROOT_DIR}/configs/official-base.env" "${TEMP_DIR}/"
cp "${ROOT_DIR}/configs/official-base.packages" "${TEMP_DIR}/"
cp "${ROOT_DIR}/configs/custom-packages.env" "${TEMP_DIR}/"
cp "${manifest_source}" "${TEMP_DIR}/installed-package-manifest.txt"
(cd "${ROOT_DIR}" && sha256sum patches/openwrt/*.patch patches/homeproxy/*.patch patches/easytier/*.patch) > "${TEMP_DIR}/source-patches.sha256"

VERIFY_DIR="$(mktemp -d)"
tar -xf "${TEMP_DIR}/$(basename "${sysupgrade}")" -C "${VERIFY_DIR}"
root_image="${VERIFY_DIR}/sysupgrade-hiveton_h5000m/root"
root_listing="${VERIFY_DIR}/root-listing.txt"
test -s "${root_image}"
unsquashfs -ll "${root_image}" > "${root_listing}"

grep -Eq '^-rwxr-xr-x .*squashfs-root/etc/uci-defaults/90-h5000m-base$' "${root_listing}"
grep -Eq '^-rw-r--r-- .*squashfs-root/etc/apk/keys/h5000m-plugins.pem$' "${root_listing}"
distfeeds="$(unsquashfs -cat "${root_image}" etc/apk/repositories.d/distfeeds.list)" || {
  echo "Missing APK repository list in firmware." >&2
  exit 1
}
for local_feed in argon easytier emortal fancontrol homeproxy netmode qmodem; do
  if grep -Eq "^https?://.*/${local_feed}/packages\\.adb$" <<<"${distfeeds}"; then
    echo "Local feed ${local_feed} is exposed as an unreachable remote APK repository." >&2
    exit 1
  fi
  grep -Eq "^# .*/${local_feed}/packages\\.adb$" <<<"${distfeeds}" || {
    echo "Expected commented-out local feed entry for ${local_feed} in APK repositories." >&2
    exit 1
  }
done
grep -Eq '^https?://.*/targets/mediatek/filogic/packages/packages\.adb$' <<<"${distfeeds}"
grep -Eq '^https?://.*/packages/aarch64_cortex-a53/base/packages\.adb$' <<<"${distfeeds}"
grep -Eq '^https?://.*/packages/aarch64_cortex-a53/luci/packages\.adb$' <<<"${distfeeds}"
grep -Eq '^https?://.*/packages/aarch64_cortex-a53/packages/packages\.adb$' <<<"${distfeeds}"
echo "Verified firmware APK repositories exclude local custom feeds"
grep -Eq '^-rwxr-xr-x .*squashfs-root/etc/init.d/uhttpd$' "${root_listing}"
grep -Eq '^-rwxr-xr-x .*squashfs-root/etc/init.d/miniupnpd$' "${root_listing}"
grep -Eq '^-rwxr-xr-x .*squashfs-root/usr/sbin/h5000m-online-upgrade$' "${root_listing}"
grep -Eq '^-rw-r--r-- .*squashfs-root/www/luci-static/resources/view/h5000m-upgrade\.js$' "${root_listing}"
grep -Eq '^-rw-r--r-- .*squashfs-root/usr/share/luci/menu\.d/luci-app-h5000m-upgrade\.json$' "${root_listing}"
grep -Eq '^-rw-r--r-- .*squashfs-root/usr/share/rpcd/acl\.d/luci-app-h5000m-upgrade\.json$' "${root_listing}"
rootfs_release_id="$(unsquashfs -cat "${root_image}" etc/h5000m-release-id)"
[ "${rootfs_release_id}" = "${H5000M_RELEASE_ID}" ] || {
  echo "Firmware release id mismatch: got ${rootfs_release_id}, expected ${H5000M_RELEASE_ID}" >&2
  exit 1
}
rootfs_features="$(unsquashfs -cat "${root_image}" etc/h5000m-features)"
[ "${rootfs_features}" = "${FEATURE_SELECTION}" ] || {
  echo "Firmware plugin feature metadata mismatch: got ${rootfs_features}, expected ${FEATURE_SELECTION}" >&2
  exit 1
}
rootfs_update_repo="$(unsquashfs -cat "${root_image}" etc/h5000m-update-repo)"
[ "${rootfs_update_repo}" = "${H5000M_UPDATE_REPO}" ] || {
  echo "Firmware private update repository mismatch: got ${rootfs_update_repo}, expected ${H5000M_UPDATE_REPO}" >&2
  exit 1
}
echo "Verified online-upgrade files and firmware release id ${H5000M_RELEASE_ID}"
grep -Eq '^-rw-r--r-- .*squashfs-root/www/index.html$' "${root_listing}"
grep -Eq 'squashfs-root/etc/sysctl\.d/99-h5000m-network\.conf$' "${root_listing}"
if feature_on ENABLE_FANCONTROL; then
  grep -Eq '^-rwxr-xr-x .*squashfs-root/etc/init.d/h5000m-fancontrol$' "${root_listing}"
  grep -Eq '^-rwxr-xr-x .*squashfs-root/usr/sbin/h5000m-fancontrol$' "${root_listing}"
  grep -Eq '^-rw-r--r-- .*squashfs-root/etc/config/h5000m_fancontrol$' "${root_listing}"
fi
if feature_on ENABLE_NETMODE; then
  grep -Eq '^-rwxr-xr-x .*squashfs-root/usr/sbin/h5000m-netmode$' "${root_listing}"
  grep -Eq '^-rw-r--r-- .*squashfs-root/etc/config/h5000m_netmode$' "${root_listing}"
fi
if feature_on ENABLE_ARGON; then
  grep -Eq 'squashfs-root/www/luci-static/argon/css/cascade\.css$' "${root_listing}"
  grep -Eq 'squashfs-root/etc/config/argon$' "${root_listing}"
fi
if feature_on ENABLE_CPUFREQ; then
  grep -Eq 'squashfs-root/etc/init\.d/cpufreq$' "${root_listing}"
fi
if feature_on ENABLE_HOMEPROXY; then
  grep -Eq 'squashfs-root/etc/init\.d/homeproxy$' "${root_listing}"
  grep -Eq 'squashfs-root/usr/bin/sing-box$' "${root_listing}"
  grep -Eq '^-rwxr-xr-x .*squashfs-root/etc/init\.d/hp-healthcheck$' "${root_listing}"
  grep -Eq '^-rwxr-xr-x .*squashfs-root/etc/homeproxy/scripts/hp-healthcheck\.sh$' "${root_listing}"
  rootfs_homeproxy_init="$(unsquashfs -cat "${root_image}" etc/init.d/homeproxy)"
  grep -Fq 'wait_for_wan6' <<<"${rootfs_homeproxy_init}" || {
    echo "HomeProxy init script is missing the IPv6 startup wait patch." >&2
    exit 1
  }
  grep -Fq 'wan6_trigger' <<<"${rootfs_homeproxy_init}" || {
    echo "HomeProxy init script is missing the debounced wan6 trigger patch." >&2
    exit 1
  }
fi
if feature_on ENABLE_EASYTIER; then
  grep -Eq 'squashfs-root/etc/init\.d/easytier$' "${root_listing}"
  grep -Eq 'squashfs-root/usr/bin/easytier-core$' "${root_listing}"
fi
if feature_on ENABLE_QMODEM; then
  grep -Eq 'squashfs-root/usr/share/luci/menu\.d/luci-app-qmodem-next\.json$' "${root_listing}"
fi
if grep -Eq 'squashfs-root/etc/init\.d/ttyd$' "${root_listing}"; then
  echo "ttyd must not be present in the firmware." >&2
  exit 1
fi

base_defaults="$(unsquashfs -cat "${root_image}" etc/uci-defaults/90-h5000m-base)"
grep -Fq "''|192.168.1.1|192.168.1.1/24|192.168.10.1|192.168.10.1/24)" <<<"${base_defaults}"
grep -Fq "uci -q add_list network.lan.ipaddr='10.0.0.1/24'" <<<"${base_defaults}"
grep -Fq 'uci -q delete network.lan.netmask' <<<"${base_defaults}"
if feature_on ENABLE_ARGON; then
  grep -Fq "luci.main.mediaurlbase='/luci-static/argon'" <<<"${base_defaults}"
else
  if grep -Fq "luci.main.mediaurlbase='/luci-static/argon'" <<<"${base_defaults}"; then
    echo "Argon is disabled but product defaults still select the Argon theme." >&2
    exit 1
  fi
fi
grep -Fq "legacy_rates=0" <<<"${base_defaults}"
grep -Fq "network.globals.packet_steering='1'" <<<"${base_defaults}"
grep -Fq "firewall.@defaults[0].flow_offloading='1'" <<<"${base_defaults}"
grep -Fq "firewall.@defaults[0].synflood_protect='1'" <<<"${base_defaults}"
grep -Fq "uhttpd.main.no_dirlists='1'" <<<"${base_defaults}"
grep -q "redirect_https='1'" <<<"${base_defaults}"
grep -q "PasswordAuth='on'" <<<"${base_defaults}"
grep -q "RootPasswordAuth='on'" <<<"${base_defaults}"
grep -q "echo 'root:root' | chpasswd" <<<"${base_defaults}"
grep -q "hostname='GWF'" <<<"${base_defaults}"
grep -q 'ssid=H5000M' <<<"${base_defaults}"
grep -q 'key=77778888' <<<"${base_defaults}"
grep -q 'htmode=EHT40' <<<"${base_defaults}"
grep -q 'htmode=EHT160' <<<"${base_defaults}"
grep -q 'encryption=sae-mixed' <<<"${base_defaults}"
grep -q "ieee80211w=1" <<<"${base_defaults}"
grep -Fq 'uci -q set "${radio}.disabled=0"' <<<"${base_defaults}"
grep -Fq 'uci -q set "${iface}.disabled=0"' <<<"${base_defaults}"
grep -Fq 'uci -q delete "${iface}.bss_transition"' <<<"${base_defaults}"
if grep -Eq 'uci .*set .*bss_transition' <<<"${base_defaults}"; then
  echo "Unsupported bss_transition setting would prevent the default APs from starting." >&2
  exit 1
fi
if grep -Eq 'uci .*set .*ttyd|/etc/init.d/ttyd (enable|start)' <<<"${base_defaults}"; then
  echo "ttyd must not be enabled by the product defaults." >&2
  exit 1
fi

manifest="${TEMP_DIR}/installed-package-manifest.txt"
for package in "${enabled_required_packages[@]}"; do
  grep -Eq "^${package}[[:space:]]" "${manifest}" || {
    echo "Required firmware package is missing: ${package}" >&2
    exit 1
  }
done
forbidden_packages="$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "${ROOT_DIR}/configs/forbidden-base.packages" | paste -sd '|' -)"
if grep -Eq "^(${forbidden_packages})[[:space:]]" "${manifest}"; then
  echo "A forbidden package leaked into the source-built firmware." >&2
  grep -E "^(${forbidden_packages})[[:space:]]" "${manifest}" >&2
  exit 1
fi

grep -Eq '^-rwxr-xr-x .*squashfs-root/usr/sbin/dnsmasq$' "${root_listing}"
if ! unsquashfs -cat "${root_image}" usr/sbin/dnsmasq | strings | awk 'index($0, " no-nftset ") { found=1 } END { exit !found }'; then
  echo "The source-built dnsmasq does not advertise the expected no-nftset compact build." >&2
  exit 1
fi

installed_db="$(unsquashfs -cat "${root_image}" lib/apk/db/installed)"
actual_kernel_package="$(printf '%s\n' "${installed_db}" | awk -F: '$1=="P" {p=$2} $1=="V" && p=="kernel" {v=substr($0,3)} END {print v}')"
actual_kernel="${actual_kernel_package%%~*}"
actual_abi="${actual_kernel_package#*~}"
actual_abi="${actual_abi%%-*}"
[ "${actual_kernel}" = "${OPENWRT_KERNEL}" ] || {
  echo "Kernel version does not match the reviewed release: got ${actual_kernel}, expected ${OPENWRT_KERNEL}" >&2
  exit 1
}
[ -n "${actual_abi}" ] || {
  echo "Could not determine built kernel ABI" >&2
  exit 1
}
if feature_on ENABLE_EASYTIER; then
  actual_easytier_version="$(printf '%s\n' "${installed_db}" | awk -F: '$1=="P" {p=$2} $1=="V" && p=="easytier" {v=substr($0,3)} END {print v}')"
  actual_easytier_luci_version="$(printf '%s\n' "${installed_db}" | awk -F: '$1=="P" {p=$2} $1=="V" && p=="luci-app-easytier" {v=substr($0,3)} END {print v}')"
  [ "${actual_easytier_version%%-r*}" = "${EASYTIER_VERSION}" ] || {
    echo "Installed EasyTier core package mismatch: got ${actual_easytier_version:-missing}, expected ${EASYTIER_VERSION}" >&2
    exit 1
  }
  [ "${actual_easytier_luci_version%%-r*}" = "${EASYTIER_VERSION}" ] || {
    echo "Installed luci-app-easytier package mismatch: got ${actual_easytier_luci_version:-missing}, expected ${EASYTIER_VERSION}" >&2
    exit 1
  }
  echo "Verified installed EasyTier packages: easytier ${actual_easytier_version}, luci-app-easytier ${actual_easytier_luci_version}"
fi
release="$(unsquashfs -cat "${root_image}" etc/openwrt_release)"
grep -Fq "DISTRIB_RELEASE='${OPENWRT_VERSION}'" <<<"${release}"
echo "Verified kernel ${actual_kernel} ABI ${actual_abi} from full source build"

mapfile -t dtb_candidates < <(find "${SOURCE_DIR}/build_dir" -type f \
  -name '*mt7987a-hiveton-h5000m.dtb' -size +0c -print | sort)
[ "${#dtb_candidates[@]}" -ge 1 ] || {
  echo "Compiled H5000M DTB was not found in the source build tree." >&2
  exit 1
}
dtb_path="${dtb_candidates[0]}"
if ! dtb_text="$(dtc -I dtb -O dts "${dtb_path}" 2>/dev/null)"; then
  echo "Failed to decompile compiled H5000M DTB: ${dtb_path}" >&2
  exit 1
fi
if feature_on ENABLE_FANCONTROL; then
  if grep -Eq 'cpu-active-high|cpu-active-low|cpu-passive' <<<"${dtb_text}"; then
    echo "Compiled H5000M DTB still contains kernel fan cooling maps." >&2
    exit 1
  fi
  grep -q 'cpu-thermal' <<<"${dtb_text}" || {
    echo "Compiled H5000M DTB lost the CPU thermal zone unexpectedly." >&2
    exit 1
  }
  echo "Verified compiled H5000M DTB removes kernel fan cooling maps"
else
  for cooling_node in cpu-active-high cpu-active-low cpu-passive; do
    grep -Fq "${cooling_node}" <<<"${dtb_text}" || {
      echo "Compiled H5000M DTB lost expected kernel fan cooling node while fancontrol is disabled: ${cooling_node}" >&2
      exit 1
    }
  done
  grep -q 'cpu-thermal' <<<"${dtb_text}" || {
    echo "Compiled H5000M DTB lost the CPU thermal zone unexpectedly." >&2
    exit 1
  }
  echo "Verified compiled H5000M DTB retains kernel fan cooling maps (fancontrol disabled)"
fi

if grep -Eq "squashfs-root/lib/modules/${OPENWRT_KERNEL}/nft_socket\.ko$" "${root_listing}"; then
  echo "Unused nft socket module leaked into the firmware." >&2
  exit 1
fi
net_sysctl="$(unsquashfs -cat "${root_image}" etc/sysctl.d/99-h5000m-network.conf)"
grep -Fq 'net.ipv4.tcp_congestion_control = bbr' <<<"${net_sysctl}"
grep -Fq 'net.core.default_qdisc = fq' <<<"${net_sysctl}"
grep -Fq 'net.ipv4.tcp_tw_reuse = 1' <<<"${net_sysctl}"
grep -Fq 'net.ipv4.tcp_fin_timeout = 30' <<<"${net_sysctl}"
grep -Fq 'net.ipv4.tcp_keepalive_time = 600' <<<"${net_sysctl}"
python3 - "${TEMP_DIR}/profiles.json" "${OPENWRT_VERSION}" "${OPENWRT_REVISION}" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d['version_number'] == sys.argv[2] and d['version_code'] == sys.argv[3]
assert 'hiveton_h5000m' in d['profiles']
PY

manifest_has() {
  grep -Eq "^${1}[[:space:]]" "${manifest}"
}
bool_field() {
  if manifest_has "$1"; then
    printf 'true'
  else
    printf 'false'
  fi
}
{
  echo "build_system=openwrt-source"
  echo "openwrt_version=${OPENWRT_VERSION}"
  echo "release_channel=stable"
  echo "openwrt_revision=${OPENWRT_REVISION}"
  echo "openwrt_source_repo=${OPENWRT_SOURCE_REPO}"
  echo "openwrt_source_tag=${OPENWRT_SOURCE_TAG}"
  echo "openwrt_source_commit=${OPENWRT_SOURCE_COMMIT}"
  echo "release_id=${H5000M_RELEASE_ID}"
  echo "online_upgrade=github-releases"
  echo "source_patches=${SOURCE_PATCH_NAMES}"
  echo "source_patches_sha256=${SOURCE_PATCH_SHA256}"
  echo "homeproxy_patch_sha256=${homeproxy_patch_hash}"
  echo "easytier_patch_sha256=${easytier_patch_hash}"
  echo "source_build_devel_menu=true"
  echo "source_build_autoremove=true"
  echo "source_build_ccache=true"
  echo "source_build_jobs=${BUILD_JOBS}"
  echo "plugin_features=${FEATURE_SELECTION}"
  echo "easytier_commit=${EASYTIER_COMMIT}"
  echo "easytier_version=${EASYTIER_VERSION}"
  echo "kernel=${actual_kernel}"
  echo "kernel_abi=${actual_abi}"
  echo "feeds_packages_commit=${OPENWRT_FEEDS_PACKAGES_COMMIT}"
  echo "feeds_luci_commit=${OPENWRT_FEEDS_LUCI_COMMIT}"
  echo "target=${OPENWRT_TARGET}"
  echo "profile=${OPENWRT_PROFILE}"
  echo "architecture=${OPENWRT_ARCH}"
  echo "dnsmasq_variant=compact"
  echo "nft_socket_tproxy_modules_included=false"
  if feature_on ENABLE_FANCONTROL; then
    echo "fancontrol_thermal_owner=userspace"
    echo "fancontrol_cooling_maps_removed=true"
  else
    echo "fancontrol_thermal_owner=kernel"
    echo "fancontrol_cooling_maps_removed=false"
  fi
  echo "upnp_included=$(bool_field miniupnpd-nftables)"
  if feature_on ENABLE_ARGON; then
    echo "argon_theme=luci-theme-argon"
  else
    echo "argon_theme=none"
  fi
  echo "argon_theme_included=$(bool_field luci-theme-argon)"
  echo "default_lan_ip=10.0.0.1"
  if feature_on ENABLE_ARGON; then
    echo "default_theme=argon"
  else
    echo "default_theme=bootstrap"
  fi
  echo "default_hostname=GWF"
  echo "default_wifi_ssid=H5000M"
  echo "default_wifi_widths=EHT40,EHT160"
  echo "default_wifi_enabled=true"
  echo "default_wifi_security=wpa2-wpa3-mixed-pmf-optional"
  echo "ssh_password_authentication=true"
  echo "ttyd_included=$(bool_field ttyd)"
  echo "mt5700m_included=$(bool_field luci-app-mt5700m)"
  echo "qmodem_next_included=$(bool_field luci-app-qmodem-next)"
  echo "fancontrol_included=$(bool_field luci-app-h5000m-fancontrol)"
  echo "netmode_included=$(bool_field luci-app-h5000m-netmode)"
  echo "homeproxy_included=$(bool_field luci-app-homeproxy)"
  echo "easytier_included=$(bool_field easytier)"
  echo "sing_box_included=$(bool_field sing-box)"
  echo "cpufreq_included=$(bool_field cpufreq)"
  echo "vnstat2_included=$(bool_field vnstat2)"
  echo "zoneinfo_asia_included=$(bool_field zoneinfo-asia)"
  echo "flow_offloading=software"
  echo "tcp_congestion_control=bbr"
  echo "default_qdisc=fq"
} > "${TEMP_DIR}/BUILD-INFO.txt"

included_components=()
manifest_has "luci-theme-argon" && included_components+=("Argon 中文主题（luci-theme-argon + luci-app-argon-config）")
manifest_has "luci-app-homeproxy" && manifest_has "sing-box" && included_components+=("HomeProxy + sing-box")
manifest_has "easytier" && included_components+=("EasyTier 组网")
manifest_has "luci-app-qmodem-next" && included_components+=("QModem Next 与 QModem 模组工具")
manifest_has "luci-app-h5000m-fancontrol" && included_components+=("H5000M 风扇控制（设备树已由用户空间接管 PWM）")
manifest_has "luci-app-h5000m-netmode" && included_components+=("H5000M 出口优先级管理")
manifest_has "cpufreq" && included_components+=("cpufreq / luci-app-cpufreq 调频")
manifest_has "vnstat2" && included_components+=("vnstat2 流量统计")
manifest_has "zoneinfo-asia" && included_components+=("zoneinfo-asia 时区数据")
manifest_has "kmod-tcp-bbr" && manifest_has "kmod-sched" && included_components+=("BBR + FQ")
manifest_has "luci-app-upnp" && manifest_has "miniupnpd-nftables" && included_components+=("UPnP（luci-app-upnp + miniupnpd-nftables）")
{
  echo "# H5000M 集成固件 ${OPENWRT_VERSION} ${OPENWRT_REVISION}"
  echo
  echo "由 GitHub Actions 使用 OpenWrt ${OPENWRT_VERSION} 完整源码构建（\`${OPENWRT_SOURCE_TAG}\` / \`${OPENWRT_SOURCE_COMMIT}\`，Linux ${actual_kernel}）。"
  echo
  if feature_on ENABLE_FANCONTROL; then
    echo "已应用源码补丁：\`${SOURCE_PATCH_NAMES}\`，移除 CPU 热管理中的风扇 cooling map，同时保留 CPU 降频、hot、critical 保护，让用户空间风扇曲线完整控制 PWM。"
  else
    echo "未应用源码补丁（fancontrol 已禁用）：保留内核风扇 cooling maps，不设置用户空间 PWM 接管。"
  fi
  echo
  echo "插件功能开关：\`${FEATURE_SELECTION}\`"
  echo
  echo "## 实际包含的组件"
  echo
  for component in "${included_components[@]}"; do
    echo "- ${component}"
  done
  echo
  echo "ttyd 已安装：$(bool_field ttyd)；luci-app-mt5700m 已安装：$(bool_field luci-app-mt5700m)（false 表示未安装）。"
  echo
  echo "## 安全提醒"
  echo
  echo "默认 root/root 与 WiFi 密码 77778888 属于公开弱密码，首次部署后必须立即修改；实机验收见仓库 docs/acceptance.md。"
  echo "编译与静态验证通过不等于已完成实机刷机验收。"
  echo
  echo "## 可追溯信息"
  echo
  echo "- OpenWrt 源码：\`${OPENWRT_SOURCE_TAG}\` / \`${OPENWRT_SOURCE_COMMIT}\`"
  echo "- 固件版本标识：\`${H5000M_RELEASE_ID}\`（用于「系统 → H5000M 在线升级」检查更新）"
  echo "- 源码补丁：\`${SOURCE_PATCH_NAMES}\`（合并 SHA256：\`${SOURCE_PATCH_SHA256}\`）"
  echo "- OpenWrt feeds（packages/luci）：\`${OPENWRT_FEEDS_PACKAGES_COMMIT}\` / \`${OPENWRT_FEEDS_LUCI_COMMIT}\`"
  echo "- 产物校验值与完整包清单见同一 Release / artifact 中的 \`SHA256SUMS\`、\`installed-package-manifest.txt\` 与 \`BUILD-INFO.txt\`。"
} > "${TEMP_DIR}/RELEASE-NOTES.md"

(cd "${TEMP_DIR}" && find . -maxdepth 1 -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
rm -rf "${FINAL_DIR}"
mv "${TEMP_DIR}" "${FINAL_DIR}"
echo "Build completed: ${FINAL_DIR}"
cat "${FINAL_DIR}/SHA256SUMS"
