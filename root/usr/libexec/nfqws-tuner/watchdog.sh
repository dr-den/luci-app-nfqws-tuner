#!/bin/sh
# Lightweight nfqws strategy watchdog with hysteresis and WAN sanity check.
# Managed by /etc/init.d/nfqws-watchdog (procd).
D=/tmp/nfqws-tuner
STATE_FILE="$D/watchdog.json"
HIST_FILE="$D/watchdog-history.jsonl"
TEST_SH="/usr/libexec/nfqws-tuner/test.sh"
mkdir -p "$D/res"

FAIL_STREAK=0
LAST_SWITCH=0
LAST_SEARCH=0
SWITCHES=0
SLEEP_PID=""

json_esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r'; }
num() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }

asnobody() {
	local x=$1; shift
	start-stop-daemon -S -p /var/run/nfqws-wd.nopid -c nobody:nogroup -x "$x" -- "$@"
}

# Wake immediately on SIGUSR1 (used by LuCI "Check now" button)
trap '[ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null' USR1
trap '[ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null; exit 0' INT TERM

write_state() {
	local st="$1" act="$2" ok="$3" tot="$4" sc="$5" tls="$6" spd="$7" msg="$8"
	printf '{"running":true,"pid":%d,"state":"%s","active":"%s","last_check":%d,"fail_streak":%d,"last_ok":%d,"last_total":%d,"last_slow":%d,"last_tls_ms":%d,"last_speed":%s,"last_switch":%d,"switches":%d,"message":"%s"}\n' \
		"$$" "$st" "$(json_esc "$act")" "$(date +%s)" "$FAIL_STREAK" \
		"${ok:-0}" "${tot:-0}" "${sc:-0}" "${tls:-0}" "${spd:-0}" "$LAST_SWITCH" "$SWITCHES" \
		"$(json_esc "$msg")" > "$STATE_FILE.tmp" && mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}

append_history() {
	local from_id="$1" from_name="$2" to_id="$3" to_name="$4" reason="$5" tls="$6" spd="$7"
	printf '{"ts":%d,"from_id":"%s","from_name":"%s","to_id":"%s","to_name":"%s","reason":"%s","tls_ms":%d,"speed":%s}\n' \
		"$(date +%s)" "$(json_esc "$from_id")" "$(json_esc "$from_name")" \
		"$(json_esc "$to_id")" "$(json_esc "$to_name")" "$(json_esc "$reason")" \
		"${tls:-0}" "${spd:-0}" >> "$HIST_FILE"
	# Keep last 20 switch events
	if [ "$(wc -l < "$HIST_FILE" 2>/dev/null || echo 0)" -gt 20 ]; then
		tail -n 20 "$HIST_FILE" > "$HIST_FILE.tmp" && mv -f "$HIST_FILE.tmp" "$HIST_FILE"
	fi
}

# Verify WAN + DNS works on an unblocked Russian endpoint before blaming nfqws.
wan_ok() {
	local ip code
	ip=$(asnobody /usr/bin/nslookup ya.ru 77.88.8.8 2>/dev/null |
		awk '/^Name:/{n=1} n && /^Address/ && $NF !~ /:/ {print $NF; exit}')
	[ -n "$ip" ] || ip=$(asnobody /usr/bin/nslookup ya.ru 77.88.8.1 2>/dev/null |
		awk '/^Name:/{n=1} n && /^Address/ && $NF !~ /:/ {print $NF; exit}')
	[ -n "$ip" ] || return 1
	code=$(asnobody /usr/bin/curl -s -o /dev/null --connect-timeout 3 -m 5 \
		--resolve "ya.ru:443:$ip" -w '%{http_code}' 'https://ya.ru/' 2>/dev/null)
	[ -n "$code" ] && [ "$code" != "000" ]
}

manual_test_running() {
	local pid
	pid=$(cat "$D/runner.pid" 2>/dev/null)
	[ -n "$pid" ] && [ -d "/proc/$pid" ]
}

list_strategies() {
	uci -X show nfqws 2>/dev/null | sed -nE 's/^nfqws\.([A-Za-z0-9_]+)=strategy$/\1/p'
}

# Build candidate list: previously high-scoring strategies first, then remaining in UCI order.
ordered_candidates() {
	local skip="$1" all sid f sc
	all=$(list_strategies)
	{
		for sid in $all; do
			[ "$sid" = "$skip" ] && continue
			f="$D/res/$sid.json"
			sc=0
			if [ -f "$f" ]; then
				sc=$(jsonfilter -i "$f" -e '@.score' 2>/dev/null)
				sc=$(num "$sc" 0)
			fi
			printf '%04d %s\n' "$sc" "$sid"
		done
	} | sort -r | awk '{print $2}'
}

run_probe() {
	local args="$1"
	NFQT_MODE=fast NFQT_CHECK_STREAM="$CHECK_STREAM" \
		NFQT_MAX_TLS_MS="$MAX_TLS_MS" NFQT_MIN_SPEED_KBPS="$MIN_SPEED_KBPS" \
		NFQT_TEST_QUIC=0 "$TEST_SH" "$args"
}

sleep_interruptible() {
	sleep "$1" &
	SLEEP_PID=$!
	wait "$SLEEP_PID" 2>/dev/null || true
	SLEEP_PID=""
}

logger -t nfqws-watchdog "started (pid $$)"

# Initial short settle delay after boot/restart
sleep_interruptible 10

while true; do
	ENABLED=$(uci -q get nfqws.watchdog.enabled); ENABLED=${ENABLED:-0}
	MAIN_EN=$(uci -q get nfqws.main.enabled); MAIN_EN=${MAIN_EN:-1}
	INTERVAL=$(num "$(uci -q get nfqws.watchdog.interval)" 180)
	[ "$INTERVAL" -lt 30 ] && INTERVAL=30
	FAIL_THRESH=$(num "$(uci -q get nfqws.watchdog.fail_threshold)" 2)
	[ "$FAIL_THRESH" -lt 1 ] && FAIL_THRESH=1
	RETRY_DELAY=$(num "$(uci -q get nfqws.watchdog.retry_delay)" 15)
	[ "$RETRY_DELAY" -lt 5 ] && RETRY_DELAY=5
	COOLDOWN=$(num "$(uci -q get nfqws.watchdog.cooldown)" 600)
	MIN_SPEED_KBPS=$(num "$(uci -q get nfqws.watchdog.min_speed_kbps)" 1500)
	MAX_TLS_MS=$(num "$(uci -q get nfqws.watchdog.max_tls_ms)" 1200)
	CHECK_STREAM=$(num "$(uci -q get nfqws.watchdog.check_stream)" 1)
	BIN=$(uci -q get nfqws.main.nfqws_bin); BIN=${BIN:-/usr/bin/nfqws}
	ACTIVE=$(uci -q get nfqws.main.active)
	ACTIVE_ARGS=""
	[ -n "$ACTIVE" ] && ACTIVE_ARGS=$(uci -q get "nfqws.$ACTIVE.args")
	ACTIVE_NAME=""
	[ -n "$ACTIVE" ] && ACTIVE_NAME=$(uci -q get "nfqws.$ACTIVE.name")

	if [ "$ENABLED" != 1 ] || [ "$MAIN_EN" = 0 ]; then
		write_state "disabled" "$ACTIVE" 0 0 0 0 0 "watchdog disabled"
		sleep_interruptible "$INTERVAL"
		continue
	fi

	if [ ! -x "$BIN" ]; then
		write_state "no_binary" "$ACTIVE" 0 0 0 0 0 "nfqws binary missing"
		sleep_interruptible "$INTERVAL"
		continue
	fi

	if manual_test_running; then
		write_state "paused" "$ACTIVE" 0 0 0 0 0 "manual test running"
		sleep_interruptible 15
		continue
	fi

	if ! wan_ok; then
		write_state "wan_down" "$ACTIVE" 0 0 0 0 0 "WAN unreachable, skipping check"
		sleep_interruptible 30
		continue
	fi

	out=$(run_probe "$ACTIVE_ARGS")
	err=$(printf '%s' "$out" | jsonfilter -e '@.error' 2>/dev/null)
	if [ -n "$err" ]; then
		write_state "busy" "$ACTIVE" 0 0 0 0 0 "$err"
		sleep_interruptible 15
		continue
	fi

	ok=$(num "$(printf '%s' "$out" | jsonfilter -e '@.ok' 2>/dev/null)" 0)
	tot=$(num "$(printf '%s' "$out" | jsonfilter -e '@.total' 2>/dev/null)" 0)
	sc=$(num "$(printf '%s' "$out" | jsonfilter -e '@.slow_count' 2>/dev/null)" 0)
	ipb=$(num "$(printf '%s' "$out" | jsonfilter -e '@.ip_blocked_count' 2>/dev/null)" 0)
	tls=$(num "$(printf '%s' "$out" | jsonfilter -e '@.avg_tls' 2>/dev/null)" 0)
	spd=$(num "$(printf '%s' "$out" | jsonfilter -e '@.stream_speed' 2>/dev/null)" 0)
	cur_score=$(num "$(printf '%s' "$out" | jsonfilter -e '@.score' 2>/dev/null)" 0)
	healthy=$(printf '%s' "$out" | jsonfilter -e '@.healthy' 2>/dev/null)

	# Keep LuCI's cached result for the active strategy fresh
	if [ -n "$ACTIVE" ]; then
		printf '%s\n' "$out" > "$D/res/$ACTIVE.json"
		echo "$(date +%s)" > "$D/res/$ACTIVE.ts"
	fi

	if [ "$healthy" = "true" ]; then
		FAIL_STREAK=0
		LAST_SEARCH=0
		if [ "$ipb" -gt 0 ]; then
			write_state "ok" "$ACTIVE" "$ok" "$tot" "$sc" "$tls" "$spd" "healthy ($ok/$tot, $ipb IP-blocked, TLS ${tls}ms)"
		else
			write_state "ok" "$ACTIVE" "$ok" "$tot" "$sc" "$tls" "$spd" "healthy ($ok/$tot, TLS ${tls}ms)"
		fi
		sleep_interruptible "$INTERVAL"
		continue
	fi

	FAIL_STREAK=$((FAIL_STREAK + 1))
	reason="degraded ($ok/$tot, slow=$sc, ip_block=$ipb, TLS ${tls}ms, speed=$((spd/1024))KB/s)"
	logger -t nfqws-watchdog "active strategy $ACTIVE ($ACTIVE_NAME) $reason [streak $FAIL_STREAK/$FAIL_THRESH]"

	if [ "$FAIL_STREAK" -lt "$FAIL_THRESH" ]; then
		write_state "retrying" "$ACTIVE" "$ok" "$tot" "$sc" "$tls" "$spd" "$reason; retrying in ${RETRY_DELAY}s ($FAIL_STREAK/$FAIL_THRESH)"
		sleep_interruptible "$RETRY_DELAY"
		continue
	fi

	# Hysteresis threshold reached: verify switch and failed-search cooldowns
	now=$(date +%s)
	if [ "$LAST_SWITCH" -gt 0 ] && [ $((now - LAST_SWITCH)) -lt "$COOLDOWN" ]; then
		rem=$((COOLDOWN - (now - LAST_SWITCH)))
		write_state "cooldown" "$ACTIVE" "$ok" "$tot" "$sc" "$tls" "$spd" "$reason; cooldown ${rem}s left"
		sleep_interruptible "$INTERVAL"
		continue
	fi
	if [ "$LAST_SEARCH" -gt 0 ] && [ $((now - LAST_SEARCH)) -lt "$COOLDOWN" ]; then
		rem=$((COOLDOWN - (now - LAST_SEARCH)))
		write_state "cooldown" "$ACTIVE" "$ok" "$tot" "$sc" "$tls" "$spd" "$reason; next search in ${rem}s"
		sleep_interruptible "$INTERVAL"
		continue
	fi

	# Double-check WAN is still up before hunting for a new strategy
	if ! wan_ok; then
		FAIL_STREAK=0
		write_state "wan_down" "$ACTIVE" "$ok" "$tot" "$sc" "$tls" "$spd" "WAN dropped during retry"
		sleep_interruptible 30
		continue
	fi

	write_state "searching" "$ACTIVE" "$ok" "$tot" "$sc" "$tls" "$spd" "searching replacement strategy..."
	logger -t nfqws-watchdog "searching replacement for $ACTIVE ($ACTIVE_NAME): $reason"

	CHOSEN=""
	CHOSEN_TLS=0
	CHOSEN_SPD=0
	FALLBACK_ID=""
	FALLBACK_OK=$ok
	FALLBACK_SCORE=$((cur_score + 50))
	FALLBACK_TLS=0
	FALLBACK_SPD=0

	for sid in $(ordered_candidates "$ACTIVE"); do
		manual_test_running && break
		c_args=$(uci -q get "nfqws.$sid.args")
		[ -n "$c_args" ] || continue
		cout=$(run_probe "$c_args")
		cerr=$(printf '%s' "$cout" | jsonfilter -e '@.error' 2>/dev/null)
		[ -n "$cerr" ] && continue

		printf '%s\n' "$cout" > "$D/res/$sid.json"
		echo "$(date +%s)" > "$D/res/$sid.ts"

		c_ok=$(num "$(printf '%s' "$cout" | jsonfilter -e '@.ok' 2>/dev/null)" 0)
		c_tot=$(num "$(printf '%s' "$cout" | jsonfilter -e '@.total' 2>/dev/null)" 0)
		c_ipb=$(num "$(printf '%s' "$cout" | jsonfilter -e '@.ip_blocked_count' 2>/dev/null)" 0)
		c_tls=$(num "$(printf '%s' "$cout" | jsonfilter -e '@.avg_tls' 2>/dev/null)" 0)
		c_spd=$(num "$(printf '%s' "$cout" | jsonfilter -e '@.stream_speed' 2>/dev/null)" 0)
		c_score=$(num "$(printf '%s' "$cout" | jsonfilter -e '@.score' 2>/dev/null)" 0)
		c_healthy=$(printf '%s' "$cout" | jsonfilter -e '@.healthy' 2>/dev/null)

		if [ "$c_healthy" = "true" ]; then
			CHOSEN="$sid"
			CHOSEN_TLS="$c_tls"
			CHOSEN_SPD="$c_spd"
			break
		fi
		# Track clearly better fallback candidate (more passing endpoints, or all non-IP-blocked pass with higher score)
		if [ "$c_ok" -gt "$FALLBACK_OK" ] || { [ $((c_ok + c_ipb)) -ge "$c_tot" ] && [ "$c_tot" -gt 0 ] && [ "$c_score" -gt "$FALLBACK_SCORE" ]; }; then
			FALLBACK_ID="$sid"
			FALLBACK_OK="$c_ok"
			FALLBACK_SCORE="$c_score"
			FALLBACK_TLS="$c_tls"
			FALLBACK_SPD="$c_spd"
		fi
	done

	if [ -z "$CHOSEN" ] && [ -n "$FALLBACK_ID" ]; then
		CHOSEN="$FALLBACK_ID"
		CHOSEN_TLS="$FALLBACK_TLS"
		CHOSEN_SPD="$FALLBACK_SPD"
	fi

	if [ -n "$CHOSEN" ]; then
		NEW_NAME=$(uci -q get "nfqws.$CHOSEN.name")
		uci set "nfqws.main.active=$CHOSEN"
		uci commit nfqws
		/etc/init.d/nfqws restart >/dev/null 2>&1
		FAIL_STREAK=0
		LAST_SWITCH=$(date +%s)
		LAST_SEARCH=0
		SWITCHES=$((SWITCHES + 1))
		append_history "$ACTIVE" "${ACTIVE_NAME:-$ACTIVE}" "$CHOSEN" "${NEW_NAME:-$CHOSEN}" "$reason" "$CHOSEN_TLS" "$CHOSEN_SPD"
		logger -t nfqws-watchdog "switched $ACTIVE ($ACTIVE_NAME) -> $CHOSEN ($NEW_NAME) [TLS ${CHOSEN_TLS}ms, speed $((CHOSEN_SPD/1024))KB/s]"
		write_state "switched" "$CHOSEN" "$tot" "$tot" 0 "$CHOSEN_TLS" "$CHOSEN_SPD" "switched to ${NEW_NAME:-$CHOSEN}"
	else
		FAIL_STREAK=0
		LAST_SEARCH=$(date +%s)
		logger -t nfqws-watchdog "no better strategy found, keeping $ACTIVE ($ACTIVE_NAME)"
		write_state "no_better" "$ACTIVE" "$ok" "$tot" "$sc" "$tls" "$spd" "no better strategy found"
	fi

	sleep_interruptible "$INTERVAL"
done
