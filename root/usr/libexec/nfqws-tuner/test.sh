#!/bin/sh
# nfqws-tuner: test one nfqws strategy in isolation.
#
# Usage: test.sh "<nfqws tcp args without --qnum>"   (empty string = no bypass)
# Env options:
#   NFQT_MODE=full|fast          (default: full)
#   NFQT_CHECK_STREAM=1|0        (default: 1)
#   NFQT_UDP_ARGS="..."          (optional UDP/QUIC desync args)
#   NFQT_TEST_QUIC=1|0           (default: 1 if NFQT_UDP_ARGS is non-empty, else 0)
#   NFQT_MAX_TLS_MS=1200         (slow threshold for TLS handshake)
#   NFQT_MIN_SPEED_KBPS=1500     (slow threshold for video stream)
#   NFQT_TIMEOUT=8               (per-request curl timeout)
#   NFQT_DNS=77.88.8.8           (primary resolver)
#   NFQT_DNS2=77.88.8.1          (fallback resolver)
#
# Output: one JSON object on stdout.

ARGS="$1"
TQNUM=201
PORTS=61000-61999
TABLE=nfqws_tuner
LOCK=/var/lock/nfqws-tuner.lock
MODE=${NFQT_MODE:-full}
CHECK_STREAM=${NFQT_CHECK_STREAM:-1}
UDP_ARGS=${NFQT_UDP_ARGS:-}
if [ -n "${NFQT_TEST_QUIC:-}" ]; then
	TEST_QUIC=$NFQT_TEST_QUIC
elif [ -n "$UDP_ARGS" ]; then
	TEST_QUIC=1
else
	TEST_QUIC=0
fi

if [ "$MODE" = "fast" ]; then
	TIMEOUT=${NFQT_TIMEOUT:-6}
	STREAM_RANGE="0-1000000"
else
	TIMEOUT=${NFQT_TIMEOUT:-8}
	STREAM_RANGE="0-2000000"
fi

BIN=$(uci -q get nfqws.main.nfqws_bin); BIN=${BIN:-/usr/bin/nfqws}
BE_LIBERAL=$(uci -q get nfqws.main.be_liberal); BE_LIBERAL=${BE_LIBERAL:-1}
MAX_TLS_MS=${NFQT_MAX_TLS_MS:-$(uci -q get nfqws.watchdog.max_tls_ms)}
MAX_TLS_MS=${MAX_TLS_MS:-1200}
MIN_SPEED_KBPS=${NFQT_MIN_SPEED_KBPS:-$(uci -q get nfqws.watchdog.min_speed_kbps)}
MIN_SPEED_KBPS=${MIN_SPEED_KBPS:-1500}
DNS=${NFQT_DNS:-77.88.8.8}
DNS2=${NFQT_DNS2:-77.88.8.1}
DNSCACHE="/tmp/nfqws-tuner.dns.$$"
PROBE_UC="/usr/libexec/nfqws-tuner/quic_probe.uc"
PROBES_DIR="/usr/share/nfqws-tuner/probes"

json_esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r'; }
num() { case "$1" in ''|*[!0-9.]*) echo 0 ;; *) echo "$1" ;; esac; }

asnobody() {
	local x=$1; shift
	start-stop-daemon -S -p /var/run/nfqws-tuner.nopid -c nobody:nogroup -x "$x" -- "$@"
}

# Resolve IPv4 list with caching and DNS fallback (prevents random single-packet UDP drops).
resolve_all() {
	local host="$1" ips="" srv
	if [ -f "$DNSCACHE" ]; then
		ips=$(awk -v h="$host" '$1 == h { $1=""; sub(/^ /,""); print; exit }' "$DNSCACHE")
		[ -n "$ips" ] && { echo "$ips"; return; }
	fi
	for srv in "$DNS" "$DNS" "$DNS2"; do
		ips=$(asnobody /usr/bin/nslookup "$host" "$srv" 2>/dev/null |
			awk '/^Name:/ {n=1} n && /^Address/ && $NF !~ /:/ {printf "%s ", $NF}')
		ips=$(echo "$ips")
		if [ -n "$ips" ]; then
			printf '%s %s\n' "$host" "$ips" >> "$DNSCACHE"
			echo "$ips"
			return
		fi
	done
}

resolve_ip() {
	local host="$1" idx="${2:-1}" ips ip
	ips=$(resolve_all "$host")
	[ -n "$ips" ] || return
	ip=$(printf '%s\n' "$ips" | awk -v i="$idx" '{ if (i <= NF) print $i; else print $1 }')
	echo "$ip"
}

exec 9>"$LOCK"
flock -n 9 || { echo '{"error":"another test is running"}'; exit 1; }

cleanup() {
	[ -n "$NPID" ] && kill "$NPID" 2>/dev/null && wait "$NPID" 2>/dev/null
	nft delete table inet $TABLE 2>/dev/null
	rm -f "$DNSCACHE"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

video_url() {
	local ip idx resp u
	for idx in 1 2; do
		ip=$(resolve_ip www.youtube.com "$idx")
		[ -n "$ip" ] || return
		resp=$(asnobody /usr/bin/curl -s -m "$TIMEOUT" --local-port "$PORTS" --tlsv1.3 \
			--resolve "www.youtube.com:443:$ip" \
			-H 'Content-Type: application/json' \
			-A 'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)' \
			-d '{"context":{"client":{"clientName":"IOS","clientVersion":"20.10.4","deviceMake":"Apple","deviceModel":"iPhone16,2","osName":"iPhone","osVersion":"18.3.2.22D82","hl":"en","gl":"US"}},"videoId":"aqz-KE-bpKQ","contentCheckOk":true,"racyCheckOk":true}' \
			'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' 2>/dev/null)
		u=$(printf '%s' "$resp" | jsonfilter -e '@.streamingData.adaptiveFormats[*].url' 2>/dev/null | head -1)
		if [ -n "$u" ]; then
			printf '%s' "$u"
			return
		fi
		[ "$MODE" = "fast" ] && return
	done
}

gv_host() {
	local c=/tmp/nfqws-tuner.gvhost h
	h=$(printf '%s' "$VURL" | sed -nE 's#^https://([^/]+)/.*#\1#p')
	[ -n "$h" ] && echo "$h" > "$c"
	cat "$c" 2>/dev/null || echo "redirector.googlevideo.com"
}

curl_probe() {
	local host="$1" ip="$2" url="$3" range="$4"
	asnobody /usr/bin/curl -s -o /dev/null $range \
		--local-port "$PORTS" --connect-timeout 4 -m "$TIMEOUT" --tlsv1.3 \
		--resolve "$host:443:$ip" \
		-w '%{http_code} %{size_download} %{speed_download} %{time_appconnect} %{exitcode} %{time_connect}' \
		"$url" 2>/dev/null
}

nft delete table inet $TABLE 2>/dev/null
if [ -n "$ARGS" ] || [ -n "$UDP_ARGS" ]; then
	if [ "$BE_LIBERAL" = 1 ] && [ -w /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal ]; then
		echo 1 > /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal 2>/dev/null || true
	fi
	nft -f - <<EOF || { echo '{"error":"nft failed"}'; exit 1; }
table inet $TABLE {
	chain post {
		type filter hook postrouting priority mangle; policy accept;
		meta mark & 0x40000000 == 0 tcp sport $PORTS tcp dport 443 ct original packets 1-10 ct mark set 0x4d3 queue flags bypass to $TQNUM
		meta mark & 0x40000000 == 0 udp sport $PORTS udp dport 443 ct original packets 1-12 queue flags bypass to $TQNUM
	}
	chain pre {
		type filter hook prerouting priority mangle; policy accept;
		ct mark 0x4d3 tcp sport 443 ct reply packets 1-3 queue flags bypass to $TQNUM
	}
}
EOF
	NFQ_CMD="$ARGS"
	if [ -n "$UDP_ARGS" ]; then
		if [ -n "$NFQ_CMD" ]; then
			NFQ_CMD="$NFQ_CMD --new $UDP_ARGS"
		else
			NFQ_CMD="$UDP_ARGS"
		fi
	fi
	# shellcheck disable=SC2086
	"$BIN" --qnum=$TQNUM --uid=0:0 $NFQ_CMD >/tmp/nfqws-tuner.log 2>&1 &
	NPID=$!
	sleep 1
	if ! kill -0 $NPID 2>/dev/null; then
		printf '{"error":"nfqws failed to start: %s"}\n' "$(json_esc "$(tail -3 /tmp/nfqws-tuner.log)")"
		NPID=; exit 1
	fi
fi

set -f   # stream URL contains ? and * -- no globbing
VURL=""
if [ "$CHECK_STREAM" = 1 ]; then
	VURL=$(video_url)
fi
GV=$(gv_host)

TARGETS="https://www.youtube.com/
https://i.ytimg.com/vi/aqz-KE-bpKQ/maxresdefault.jpg
https://yt3.ggpht.com/generate_204
https://youtubei.googleapis.com/generate_204
https://$GV/generate_204"
if [ "$CHECK_STREAM" = 1 ]; then
	TARGETS="$TARGETS
${VURL:-nourl://videoplayback}"
fi

printf '{"args":"%s","gv":"%s","results":[' "$(json_esc "$ARGS")" "$GV"
first=1; ok=0; total=0; slow_count=0; ip_blocked_count=0
dpi_ok=0; dpi_total=0; ytimg_ip_blocked=false
tls_sum_ms=0; tls_cnt=0; stream_speed=0

for url in $TARGETS; do
	total=$((total+1))
	host=${url#https://}; host=${host%%/*}
	ip=$(resolve_ip "$host" 1)
	if [ -z "$ip" ]; then
		r="000 0 0 0 6 0"
	else
		case "$url" in
			*/videoplayback*) range="-r $STREAM_RANGE" ;;
			*) range="" ;;
		esac
		r=$(curl_probe "$host" "$ip" "$url" "$range")
	fi
	set -- $r
	code=$(num "$1"); size=$(num "$2"); speed=$(num "$3"); tls=$(num "$4"); ec=$(num "${5:-99}"); tcp=$(num "${6:-0}")
	pass=false
	slow=false
	ip_blocked=false
	[ "$ec" = 0 ] && [ "$code" != 0 ] && [ "$code" != 000 ] && pass=true

	# Detect IP:443 SYN-level blackhole (TCP connect never completes, time_connect == 0).
	# nfqws operates after TCP handshake on TLS ClientHello and cannot bypass IP-level drops.
	if ! $pass && [ -n "$ip" ]; then
		if [ "$ec" = 28 ] || [ "$ec" = 7 ]; then
			if awk -v t="$tcp" 'BEGIN{exit !(t == 0)}'; then
				ip_blocked=true
			fi
		fi
	fi

	# Second stability probe on a distinct IP in full mode for multi-IP DPI-filtered hosts
	if $pass && [ "$MODE" = "full" ]; then
		case "$host" in
			www.youtube.com|youtubei.googleapis.com|yt3.ggpht.com)
				ip2=$(resolve_ip "$host" 2)
				if [ -n "$ip2" ]; then
					r2=$(curl_probe "$host" "$ip2" "https://$host/generate_204" "")
					set -- $r2
					c2=$(num "$1"); t2=$(num "$4"); e2=$(num "${5:-99}"); tcp2=$(num "${6:-0}")
					if [ "$e2" != 0 ] || [ "$c2" = 0 ] || [ "$c2" = 000 ]; then
						pass=false
						code=$c2; ec=$e2; tcp=$tcp2; ip="$ip/$ip2"
					else
						# Keep the worse (higher) TLS time so stalls are visible
						tls=$(awk -v a="$tls" -v b="$t2" 'BEGIN{printf "%.6f", (b>a)?b:a}')
					fi
				fi
				;;
		esac
	fi

	case "$url" in
		*/videoplayback*)
			[ "$code" = 206 ] || [ "$code" = 200 ] || pass=false
			if $pass; then
				stream_speed=${speed%.*}
				min_bps=$((MIN_SPEED_KBPS * 1024))
				[ "${stream_speed:-0}" -lt "$min_bps" ] && slow=true
			fi
			url="https://$host/videoplayback"
			;;
	esac

	tls_ms=$(awk -v t="$tls" 'BEGIN{printf "%d", t*1000}')
	if $ip_blocked; then
		ip_blocked_count=$((ip_blocked_count + 1))
		if [ "$host" = "i.ytimg.com" ]; then
			# Static thumbnail host blocked by IP:443: report clearly, but do not blame nfqws
			ytimg_ip_blocked=true
		else
			dpi_total=$((dpi_total + 1))
		fi
	else
		dpi_total=$((dpi_total + 1))
		if $pass; then
			[ "$tls_ms" -gt "$MAX_TLS_MS" ] && slow=true
			tls_sum_ms=$((tls_sum_ms + tls_ms))
			tls_cnt=$((tls_cnt + 1))
			ok=$((ok+1))
			dpi_ok=$((dpi_ok + 1))
			$slow && slow_count=$((slow_count+1))
		fi
	fi

	[ $first = 1 ] || printf ','
	first=0
	printf '{"url":"%s","ip":"%s","code":"%s","size":%s,"speed":%s,"tcp":%s,"tls":%s,"exit":%s,"ok":%s,"slow":%s,"ip_blocked":%s}' \
		"$url" "$ip" "$code" "${size%.*}" "${speed%.*}" "$tcp" "$tls" "$ec" "$pass" "$slow" "$ip_blocked"
done

# Optional real QUIC (UDP 443) Initial -> Server Initial/Handshake verification (SCID/DCID matched)
if [ "$TEST_QUIC" = 1 ] && [ -x "$PROBE_UC" ] && [ -f "$PROBES_DIR/quic_youtube.bin" ]; then
	total=$((total+1))
	dpi_total=$((dpi_total+1))
	qip1=$(resolve_ip www.youtube.com 1)
	qip2=$(resolve_ip i.ytimg.com 1)
	qpass=false; qslow=false; qms=0; qec=28; qcode="000"
	if [ -n "$qip1" ]; then
		sp_base=$((61500 + ($$ % 300)))
		qr1=$(asnobody /usr/bin/ucode "$PROBE_UC" "$qip1" 443 "$sp_base" "$PROBES_DIR/quic_youtube.bin" 1800 2>/dev/null)
		ok1=$(printf '%s' "$qr1" | jsonfilter -e '@.ok' 2>/dev/null)
		ms1=$(printf '%s' "$qr1" | jsonfilter -e '@.ms' 2>/dev/null); ms1=$(num "$ms1")
		if $ytimg_ip_blocked || [ -z "$qip2" ]; then
			ok2="$ok1"; ms2="$ms1"
		else
			qr2=$(asnobody /usr/bin/ucode "$PROBE_UC" "$qip2" 443 "$((sp_base + 50))" "$PROBES_DIR/quic_ytimg.bin" 1800 2>/dev/null)
			ok2=$(printf '%s' "$qr2" | jsonfilter -e '@.ok' 2>/dev/null)
			ms2=$(printf '%s' "$qr2" | jsonfilter -e '@.ms' 2>/dev/null); ms2=$(num "$ms2")
		fi
		qms=$((ms1 > ms2 ? ms1 : ms2))
		if [ "$ok1" = "true" ] && [ "$ok2" = "true" ]; then
			qpass=true; qec=0; qcode="QUIC"
			[ "$qms" -gt "$MAX_TLS_MS" ] && qslow=true
			ok=$((ok+1))
			dpi_ok=$((dpi_ok+1))
			$qslow && slow_count=$((slow_count+1))
		fi
	else
		qec=6
	fi
	qtls=$(awk -v m="$qms" 'BEGIN{printf "%.6f", m/1000}')
	[ $first = 1 ] || printf ','
	first=0
	printf '{"url":"quic://www.youtube.com","ip":"%s","code":"%s","size":0,"speed":0,"tcp":0,"tls":%s,"exit":%s,"ok":%s,"slow":%s,"ip_blocked":false}' \
		"$qip1" "$qcode" "$qtls" "$qec" "$qpass" "$qslow"
fi

avg_tls=0
[ "$tls_cnt" -gt 0 ] && avg_tls=$((tls_sum_ms / tls_cnt))

score=$(awk -v ok="$dpi_ok" -v tot="$dpi_total" -v sc="$slow_count" -v spd="${stream_speed:-0}" -v tls="$avg_tls" '
BEGIN {
	base = (ok == tot && tot > 0) ? 600 : (tot > 0 ? int(ok * 400 / tot) : 0);
	pen = sc * 120;
	sbon = int(spd / 40960); if (sbon > 250) sbon = 250;
	lbon = 150 - int(tls / 4); if (lbon < 0) lbon = 0;
	s = base - pen + sbon + lbon;
	if (s < 0) s = 0;
	if (s > 1000) s = 1000;
	print s;
}')

healthy=false
[ "$dpi_ok" = "$dpi_total" ] && [ "$dpi_total" -gt 0 ] && [ "$slow_count" = 0 ] && healthy=true

printf '],"ok":%d,"total":%d,"slow_count":%d,"ip_blocked_count":%d,"avg_tls":%d,"stream_speed":%s,"score":%d,"healthy":%s}\n' \
	"$ok" "$total" "$slow_count" "$ip_blocked_count" "$avg_tls" "${stream_speed:-0}" "$score" "$healthy"
