#!/bin/sh
# shellcheck disable=SC3043
# Lightweight HomeProxy client health watchdog.
# Probes the local mixed HTTP inbound through sing-box and performs a
# rate-limited controlled HomeProxy reload when the process is alive but
# outbound traffic is not usable yet. Runtime failures are written to the
# normal HomeProxy daemon log with the [HEALTH] prefix.

RUN_DIR="/var/run/homeproxy"
LOG_PATH="$RUN_DIR/homeproxy.log"
INTERVAL="${HP_HEALTH_INTERVAL:-20}"
FAIL_THRESHOLD="${HP_HEALTH_FAIL_THRESHOLD:-2}"
COOLDOWN="${HP_HEALTH_COOLDOWN:-120}"
GRACE="${HP_HEALTH_GRACE:-15}"

log() {
	mkdir -p "$RUN_DIR" 2>/dev/null
	printf '%s [HEALTH] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_PATH"
}

health_enabled() {
	local routing_mode main_node health_opt
	health_opt="$(uci -q get homeproxy.config.health_check 2>/dev/null || true)"
	[ "$health_opt" != "0" ] || return 1
	routing_mode="$(uci -q get homeproxy.config.routing_mode 2>/dev/null || true)"
	[ -n "$routing_mode" ] || routing_mode="bypass_mainland_china"
	# Custom routing may intentionally send arbitrary traffic direct or reject
	# it, so a single local probe cannot safely decide that sing-box is broken.
	[ "$routing_mode" != "custom" ] || return 1
	main_node="$(uci -q get homeproxy.config.main_node 2>/dev/null || true)"
	[ -n "$main_node" ] && [ "$main_node" != "nil" ] || return 1
	return 0
}

probe_outbound() {
	local port code probe_url
	command -v curl >/dev/null 2>&1 || return 0
	port="$(uci -q get homeproxy.infra.mixed_port 2>/dev/null || true)"
	[ -n "$port" ] || port="5330"
	probe_url="$(uci -q get homeproxy.config.health_check_url 2>/dev/null || true)"
	[ -n "$probe_url" ] || probe_url="${HP_HEALTH_URL:-http://www.gstatic.com/generate_204}"
	code="$(curl -sS -o /dev/null -w '%{http_code}' \
		--connect-timeout 4 --max-time 8 \
		--proxy "http://127.0.0.1:${port}" "$probe_url" 2>/dev/null || true)"
	case "$code" in
		2??|3??) return 0 ;;
		*) return 1 ;;
	esac
}

main() {
	local fails=0 last_restart=0 now
	sleep "$GRACE"
	while :; do
		if ! health_enabled; then
			fails=0
			sleep "$INTERVAL"
			continue
		fi
		if ! pgrep -f "sing-box-c.json" >/dev/null 2>&1; then
			fails=0
			sleep "$INTERVAL"
			continue
		fi
		# IPv6-only nodes cannot connect while wan6 is not ready. The startup
		# wait and debounced wan6 trigger handle that condition; do not count
		# it as a hung sing-box instance here.
		if [ -x /etc/init.d/homeproxy ] \
			&& ! /etc/init.d/homeproxy wan6_status >/dev/null 2>&1; then
			fails=0
			sleep "$INTERVAL"
			continue
		fi

		if probe_outbound; then
			fails=0
		else
			fails=$((fails + 1))
			log "Outbound probe failed (${fails}/${FAIL_THRESHOLD})."
			if [ "$fails" -ge "$FAIL_THRESHOLD" ]; then
				now="$(date +%s)"
				if [ $((now - last_restart)) -ge "$COOLDOWN" ]; then
					log "sing-box is running but outbound probe failed ${fails} times; requesting controlled HomeProxy reload."
					last_restart="$now"
					fails=0
					/etc/init.d/homeproxy reload >/dev/null 2>&1 \
						|| log "Controlled HomeProxy reload failed."
				fi
			fi
		fi
		sleep "$INTERVAL"
	done
}

main "$@"
