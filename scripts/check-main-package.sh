#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PACKAGE_FILE="${ROOT_DIR}/configs/official-base.packages"
BASE_ENV="${ROOT_DIR}/configs/official-base.env"
PUBLIC_SNAPSHOT=0
if [ -f "${ROOT_DIR}/.source-snapshot" ]; then
  PUBLIC_SNAPSHOT=1
fi

required_paths=(
  .github/workflows/build.yml
  configs/official-base.env
  configs/official-base.packages
  configs/custom-packages.env
  configs/source-build.seed
  custom-feeds/emortal/cpufreq/Makefile
  custom-feeds/emortal/luci-app-cpufreq/Makefile
  custom-feeds/sing-box/Makefile
  custom-feeds/sing-box/files/config.json
  official-base-files/etc/apk/keys/h5000m-plugins.pem
  official-base-files/etc/sysctl.d/99-h5000m-network.conf
  official-base-files/etc/uci-defaults/90-h5000m-base
  official-base-files/usr/sbin/h5000m-online-upgrade
  official-base-files/www/luci-static/resources/view/h5000m-upgrade.js
  official-base-files/usr/share/luci/menu.d/luci-app-h5000m-upgrade.json
  official-base-files/usr/share/rpcd/acl.d/luci-app-h5000m-upgrade.json
  official-base-files/etc/init.d/hp-healthcheck
  official-base-files/etc/homeproxy/scripts/hp-healthcheck.sh
  scripts/build-source-firmware.sh
  scripts/emit-ci-failure.py
  scripts/check-main-package.sh
  scripts/check-product-safety.sh
  scripts/run-static-checks.sh
  scripts/test-base-policy.sh
  scripts/update-pins.py
  scripts/test-update-pins.py
  patches/openwrt-feeds/0001-python3-host-disable-pgo.patch
  patches/openwrt/0001-h5000m-userspace-fan-control.patch
  patches/homeproxy/0001-boot-wait-ipv6-debounce-health.patch
  patches/easytier/0001-fix-version-mk-include.patch
)
if [ "${PUBLIC_SNAPSHOT}" -eq 0 ]; then
  required_paths+=(
    docs/acceptance.md
    .github/workflows/update-pins.yml
    .github/workflows/sync-public.yml
    public-repo/workflows/build.yml
    scripts/build-custom-packages.sh
    scripts/build-official-base-local.sh
    scripts/verify-device.sh
    scripts/check-package-lists.py
    scripts/sync-public-repo.sh
    patches/imagebuilder/0001-fix-apk-abi-tag-parsing.patch
    patches/imagebuilder/0002-upgrade-installed-packages.patch
  )
fi
for path in "${required_paths[@]}"; do
  [ -f "${ROOT_DIR}/${path}" ] || {
    echo "Missing required main-package file: ${path}" >&2
    exit 1
  }
done

for directory in files packages integrated-daed-files; do
  if [ -d "${ROOT_DIR}/${directory}" ] && \
     find "${ROOT_DIR}/${directory}" \( -type f -o -type l \) -print -quit | grep -q .; then
    echo "Legacy custom source files must not exist in the main package: ${directory}" >&2
    exit 1
  fi
done
if [ -d "${ROOT_DIR}/patches" ]; then
  unexpected_patch_entry="$(find "${ROOT_DIR}/patches" -mindepth 1 -maxdepth 1 ! -name easytier ! -name homeproxy ! -name imagebuilder ! -name openwrt ! -name openwrt-feeds -print -quit)"
  if [ -n "${unexpected_patch_entry}" ]; then
    echo "Only reviewed easytier/homeproxy/imagebuilder/openwrt/openwrt-feeds patches are allowed under patches/: ${unexpected_patch_entry#${ROOT_DIR}/}" >&2
    exit 1
  fi
fi

# shellcheck source=../configs/official-base.env
source "${BASE_ENV}"
[[ "${OPENWRT_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
[ "${OPENWRT_BASE_URL}" = "https://downloads.openwrt.org/releases/${OPENWRT_VERSION}/targets/mediatek/filogic" ]
[ "${IMAGEBUILDER_FILE}" = "openwrt-imagebuilder-${OPENWRT_VERSION}-mediatek-filogic.Linux-x86_64.tar.zst" ]
[[ "${OPENWRT_REVISION}" =~ ^r[0-9]+-[0-9a-f]+$ ]]
[[ "${IMAGEBUILDER_SHA256}" =~ ^[0-9a-f]{64}$ ]]
[ "${OPENWRT_PROFILE}" = "hiveton_h5000m" ]
[ "${OPENWRT_TARGET}" = "mediatek/filogic" ]
[ "${OPENWRT_ARCH}" = "aarch64_cortex-a53" ]
[[ "${OPENWRT_KERNEL}" =~ ^[0-9]+.[0-9]+.[0-9]+$ ]]
[[ "${OPENWRT_KERNEL_ABI}" =~ ^[0-9a-f]{32}$ ]]
[ "${OPENWRT_SOURCE_REPO}" = "https://github.com/openwrt/openwrt.git" ]
[ "${OPENWRT_SOURCE_TAG}" = "v${OPENWRT_VERSION}" ]
[[ "${OPENWRT_SOURCE_COMMIT}" =~ ^[0-9a-f]{40}$ ]]

# shellcheck source=../configs/custom-packages.env
source "${ROOT_DIR}/configs/custom-packages.env"
for feed_commit in OPENWRT_FEEDS_BASE_COMMIT OPENWRT_FEEDS_PACKAGES_COMMIT OPENWRT_FEEDS_LUCI_COMMIT; do
  [[ "${!feed_commit}" =~ ^[0-9a-f]{40}$ ]] || {
    echo "Invalid pinned OpenWrt feed commit: ${feed_commit}" >&2
    exit 1
  }
done

package_lines() {
  sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "${PACKAGE_FILE}"
}

duplicates="$(package_lines | sort | uniq -d)"
[ -z "${duplicates}" ] || {
  echo "Duplicate entries in official-base.packages:" >&2
  echo "${duplicates}" >&2
  exit 1
}

has_package() {
  local expected="$1"
  package_lines | grep -Fx -- "${expected}" >/dev/null
}

required_packages=(
  luci luci-ssl luci-i18n-base-zh-cn
  luci-i18n-firewall-zh-cn luci-i18n-package-manager-zh-cn
  luci-theme-argon luci-app-argon-config luci-i18n-argon-config-zh-cn
  luci-app-package-manager luci-app-upnp luci-i18n-upnp-zh-cn
  miniupnpd-nftables
  sing-box luci-app-homeproxy luci-i18n-homeproxy-zh-cn
  firewall4 kmod-nft-tproxy kmod-tun kmod-inet-diag kmod-nft-offload
  ip-full ucode-mod-digest
  easytier luci-app-easytier luci-i18n-easytier-zh-cn luci-compat
  qmodem qmodem-settings qmodem-smsd sms-forwarder-next sms-tool_q
  modem_scan libqmodem-sms qmodem-seal quectel-CM-5G-M tom_modem
  ubus-at-daemon ndisc6 luci-app-qmodem-next luci-i18n-qmodem-next-zh-cn
  luci-app-h5000m-fancontrol luci-i18n-h5000m-fancontrol-zh-cn
  luci-app-h5000m-netmode luci-i18n-h5000m-netmode-zh-cn
  zoneinfo-asia cpufreq luci-app-cpufreq luci-i18n-cpufreq-zh-cn
  vnstat2 luci-app-vnstat2 luci-i18n-vnstat2-zh-cn
  kmod-tcp-bbr kmod-sched
)
for package in "${required_packages[@]}"; do
  has_package "${package}" || {
    echo "Required package is absent from the main-package list: ${package}" >&2
    exit 1
  }
done

mapfile -t forbidden_packages < <(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "${ROOT_DIR}/configs/forbidden-base.packages")
for package in "${forbidden_packages[@]}"; do
  if has_package "${package}"; then
    echo "Plugin-owned package is forbidden in the main package: ${package}" >&2
    exit 1
  fi
done

bash -n "${ROOT_DIR}/scripts/build-source-firmware.sh"
sh -n "${ROOT_DIR}/official-base-files/etc/uci-defaults/90-h5000m-base"
if [ "${PUBLIC_SNAPSHOT}" -eq 0 ]; then
  bash -n "${ROOT_DIR}/scripts/build-official-base-local.sh"
  bash -n "${ROOT_DIR}/scripts/build-custom-packages.sh"
  sh -n "${ROOT_DIR}/scripts/verify-device.sh"
fi
grep -q 'delete network.globals.ula_prefix' \
  "${ROOT_DIR}/official-base-files/etc/uci-defaults/90-h5000m-base"
grep -q "add_list network.lan.ipaddr='10.0.0.1/24'" \
  "${ROOT_DIR}/official-base-files/etc/uci-defaults/90-h5000m-base"
grep -q "mediaurlbase='/luci-static/argon'" \
  "${ROOT_DIR}/official-base-files/etc/uci-defaults/90-h5000m-base"
grep -q 'tcp_congestion_control = bbr' \
  "${ROOT_DIR}/official-base-files/etc/sysctl.d/99-h5000m-network.conf"
grep -q 'default_qdisc = fq' \
  "${ROOT_DIR}/official-base-files/etc/sysctl.d/99-h5000m-network.conf"
for cooling_node in cpu-active-high cpu-active-low cpu-passive; do
  grep -Fq "/delete-node/ ${cooling_node};" \
    "${ROOT_DIR}/patches/openwrt/0001-h5000m-userspace-fan-control.patch"
done
openssl pkey -pubin \
  -in "${ROOT_DIR}/official-base-files/etc/apk/keys/h5000m-plugins.pem" \
  -noout >/dev/null

privacy_regex='(vless://|vmess://|trojan://|ss://|hysteria2?://|-----BEGIN [A-Z ]*PRIVATE KEY-----|github_pat_[A-Za-z0-9_]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|https?://[^[:space:]/]+:[^[:space:]@]+@|Authorization:[[:space:]]*(Basic|Bearer)[[:space:]]+[A-Za-z0-9._~+/-]+)'
workspace_files=(.github/workflows/build.yml)
if [ "${PUBLIC_SNAPSHOT}" -eq 0 ]; then
  workspace_files+=(
    .github/workflows/update-pins.yml
    .github/workflows/sync-public.yml
    public-repo/workflows/build.yml
  )
fi
if grep -nE 'actions/(checkout|cache|cache/restore|cache/save|upload-artifact|setup-python|attest-build-provenance)@(v[0-9]+|main|master)([^0-9a-f]|$)' "${workspace_files[@]}"; then
  echo "GitHub Actions must be pinned to full commit SHAs." >&2
  exit 1
fi
if grep -nE 'webhook\.site|refs/heads/ci-(debug|probe)|push.*--force.*ci-' "${workspace_files[@]}"; then
  echo "Temporary CI debug logging or branches must not remain in workflows." >&2
  exit 1
fi
privacy_leak=0
while IFS= read -r path; do
  case "${path}" in
    "${ROOT_DIR}/scripts/check-main-package.sh") continue ;;
  esac
  if grep -qEI "${privacy_regex}" "${path}"; then
    echo "Potential credential, private key, or proxy endpoint in: ${path#${ROOT_DIR}/}" >&2
    privacy_leak=1
  fi

  # Public examples use /home/builder. Reject user-specific home directories
  # and Windows profile paths without echoing their potentially private value.
  while IFS= read -r home_path; do
    case "${home_path}" in
      /home/builder) ;;
      *)
        echo "Potential user-specific home path in: ${path#${ROOT_DIR}/}" >&2
        privacy_leak=1
        ;;
    esac
  done < <(grep -Eo '/home/[A-Za-z0-9._-]+' "${path}" | sort -u || true)
  if grep -qE '([A-Za-z]:\\Users\\|\\\\[0-9]{1,3}(\.[0-9]{1,3}){3}\\)' "${path}"; then
    echo "Potential local Windows or network path in: ${path#${ROOT_DIR}/}" >&2
    privacy_leak=1
  fi
done < <(find "${ROOT_DIR}" \
  -path "${ROOT_DIR}/.git" -prune -o \
  -path "${ROOT_DIR}/.codex-remote-attachments" -prune -o \
  -path "${ROOT_DIR}/.work" -prune -o \
  -path "${ROOT_DIR}/artifacts" -prune -o \
  -path "${ROOT_DIR}/codex-thread-data" -prune -o \
  -path "${ROOT_DIR}/logs" -prune -o \
  -path "${ROOT_DIR}/outputs" -prune -o \
  -path '*/__pycache__' -prune -o \
  -type f -print)
if [ "${privacy_leak}" -ne 0 ]; then
  echo "Private proxy material or a private key is forbidden in the main repository." >&2
  exit 1
fi

if git -C "${ROOT_DIR}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git -C "${ROOT_DIR}" diff --check
fi
echo "Main-package boundary check passed."
