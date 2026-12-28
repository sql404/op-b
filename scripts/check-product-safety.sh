#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEFAULTS="${ROOT}/official-base-files/etc/uci-defaults/90-h5000m-base"
KEEP="${ROOT}/official-base-files/lib/upgrade/keep.d/h5000m-base"

grep -q "MARKER='/etc/h5000m-defaults-applied'" "${DEFAULTS}"
grep -q 'touch "${MARKER}"' "${DEFAULTS}"
grep -qx '/etc/h5000m-defaults-applied' "${KEEP}"
grep -q 'root_hash=' "${DEFAULTS}"
grep -q "hostname='GWF'" "${DEFAULTS}"
grep -q 'configure_wifi=0' "${DEFAULTS}"
grep -q 'custom_wifi=0' "${DEFAULTS}"
grep -q "\\[ \"\\\${custom_wifi}\" = '0' \\] || configure_wifi=0" "${DEFAULTS}"
grep -Fq "''|192.168.1.1|192.168.1.1/24|192.168.10.1|192.168.10.1/24)" "${DEFAULTS}"
grep -Fq "uci -q add_list network.lan.ipaddr='10.0.0.1/24'" "${DEFAULTS}"
grep -Fq 'uci -q delete network.lan.netmask' "${DEFAULTS}"

# Argon theme and Chinese UI are selected on first boot.
grep -Fq "luci.main.mediaurlbase='/luci-static/argon'" "${DEFAULTS}"
grep -Fq "uci -q set luci.main.lang='zh_cn'" "${DEFAULTS}"

# ttyd must be disabled and uninstalled.
if grep -Eq '/etc/init.d/ttyd (enable|start)' "${DEFAULTS}"; then
  echo 'ttyd must not be enabled by product defaults' >&2
  exit 1
fi
grep -q 'rm -f /etc/config/ttyd' "${DEFAULTS}"

# WiFi performance/security defaults.
grep -q "country=CN" "${DEFAULTS}"
grep -q "htmode=EHT40" "${DEFAULTS}"
grep -q "htmode=EHT160" "${DEFAULTS}"
grep -q "encryption=sae-mixed" "${DEFAULTS}"
grep -q "ieee80211w=1" "${DEFAULTS}"
grep -q "legacy_rates=0" "${DEFAULTS}"

# Wired performance/security defaults.
grep -q "network.globals.packet_steering='1'" "${DEFAULTS}"
grep -q "igmp_snooping=1" "${DEFAULTS}"
grep -Fq "firewall.@defaults[0].synflood_protect='1'" "${DEFAULTS}"
grep -Fq "firewall.@defaults[0].flow_offloading='1'" "${DEFAULTS}"
grep -q "uhttpd.main.no_dirlists='1'" "${DEFAULTS}"

# BBR + FQ defaults are shipped as a sysctl.d drop-in.
grep -q 'net.ipv4.tcp_congestion_control = bbr' "${ROOT}/official-base-files/etc/sysctl.d/99-h5000m-network.conf"
grep -q 'net.core.default_qdisc = fq' "${ROOT}/official-base-files/etc/sysctl.d/99-h5000m-network.conf"
grep -q 'net.ipv4.tcp_tw_reuse = 1' "${ROOT}/official-base-files/etc/sysctl.d/99-h5000m-network.conf"
grep -q 'net.ipv4.tcp_fin_timeout = 30' "${ROOT}/official-base-files/etc/sysctl.d/99-h5000m-network.conf"
grep -q 'net.ipv4.tcp_keepalive_time = 600' "${ROOT}/official-base-files/etc/sysctl.d/99-h5000m-network.conf"

# The full-source build ships a device-tree patch that removes the kernel fan
# cooling maps while preserving CPU thermal protection.
for cooling_node in cpu-active-high cpu-active-low cpu-passive; do
  grep -Fq "/delete-node/ ${cooling_node};" \
    "${ROOT}/patches/openwrt/0001-h5000m-userspace-fan-control.patch"
done

echo 'base product safety checks passed'
