#!/bin/sh
# nfqws-tuner: test one nfqws strategy in isolation.
#
# Usage: test.sh "<nfqws args without --qnum>"   (empty string = no bypass)
# Output: one JSON object on stdout.
#
# Isolation: a temporary nfqws runs on its own queue (TQNUM) and only packets
# from curl's fixed source-port range (outside the kernel's ephemeral range,
# so mihomo can never pick them) are queued to it. curl runs as nobody:nogroup
# because OpenClash skips gid 65534 (that is how mihomo's own traffic escapes
# the tproxy), so the test goes straight out of WAN like the NFQWS outbound.
# Live traffic in "inet zapret" / queue 200 is untouched.

ARGS="$1"
TQNUM=201
PORTS=61000-61999
TABLE=nfqws_tuner
LOCK=/var/lock/nfqws-tuner.lock
TIMEOUT=${NFQT_TIMEOUT:-8}
BIN=$(uci -q get nfqws.main.nfqws_bin); BIN=${BIN:-/usr/bin/nfqws}

json_esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n\r'; }
num() { case "$1" in ''|*[!0-9.]*) echo 0 ;; *) echo "$1" ;; esac; }

# Run as nobody:nogroup. The bogus pidfile stops start-stop-daemon from
# refusing to start because "curl is already running" somewhere else.
asnobody() {
	local x=$1; shift
	start-stop-daemon -S -p /var/run/nfqws-tuner.nopid -c nobody:nogroup -x "$x" -- "$@"
}

# Real IPv4 of a host. Router DNS is mihomo in fake-ip mode, which hands out
# 198.18.x.x for anything not in fake-ip-filter (youtubei.googleapis.com is
# not), and those only work through mihomo itself. So ask a public resolver
# directly, as nobody so OpenClash leaves the query alone.
resolve() {
	asnobody /usr/bin/nslookup "$1" "$DNS" 2>/dev/null |
		awk '/^Name:/ {n=1} n && /^Address/ && $NF !~ /:/ {print $NF; exit}'
}
DNS=${NFQT_DNS:-77.88.8.8}

exec 9>"$LOCK"
flock -n 9 || { echo '{"error":"another test is running"}'; exit 1; }

cleanup() {
	[ -n "$NPID" ] && kill "$NPID" 2>/dev/null && wait "$NPID" 2>/dev/null
	nft delete table inet $TABLE 2>/dev/null
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# Real playback check: ask InnerTube (iOS client, needs no login/PO token)
# for a stream URL through the strategy under test, then pull ~2 MB of it.
# DPI that lets the handshake through but stalls the stream after ~16 KB
# shows up only here. The URL is bound to the WAN IP, which is fine since
# the test leaves through WAN just like the NFQWS outbound.
video_url() {
	local ip
	ip=$(resolve www.youtube.com)
	[ -n "$ip" ] || return
	asnobody /usr/bin/curl -s -m $TIMEOUT --local-port $PORTS --resolve "www.youtube.com:443:$ip" \
		-H 'Content-Type: application/json' \
		-A 'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)' \
		-d '{"context":{"client":{"clientName":"IOS","clientVersion":"20.10.4","deviceMake":"Apple","deviceModel":"iPhone16,2","osName":"iPhone","osVersion":"18.3.2.22D82","hl":"en","gl":"US"}},"videoId":"aqz-KE-bpKQ","contentCheckOk":true,"racyCheckOk":true}' \
		'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' 2>/dev/null |
		jsonfilter -e '@.streamingData.adaptiveFormats[*].url' 2>/dev/null | head -1
}

# googlevideo node assigned to this WAN IP: taken from the stream URL above,
# remembered between runs so strategies that fail the player call still get
# a handshake check against the right node.
gv_host() {
	local c=/tmp/nfqws-tuner.gvhost h
	h=$(printf '%s' "$VURL" | sed -nE 's#^https://([^/]+)/.*#\1#p')
	[ -n "$h" ] && echo "$h" > $c
	cat $c 2>/dev/null || echo "redirector.googlevideo.com"
}

nft delete table inet $TABLE 2>/dev/null
if [ -n "$ARGS" ]; then
	nft -f - <<EOF || { echo '{"error":"nft failed"}'; exit 1; }
table inet $TABLE {
	chain post {
		type filter hook postrouting priority mangle; policy accept;
		meta mark & 0x40000000 == 0 tcp sport $PORTS tcp dport 443 ct original packets 1-8 queue flags bypass to $TQNUM
	}
}
EOF
	# shellcheck disable=SC2086
	"$BIN" --qnum=$TQNUM --uid=0:0 $ARGS >/tmp/nfqws-tuner.log 2>&1 &
	NPID=$!
	sleep 1
	if ! kill -0 $NPID 2>/dev/null; then
		printf '{"error":"nfqws failed to start: %s"}\n' "$(json_esc "$(tail -3 /tmp/nfqws-tuner.log)")"
		NPID=; exit 1
	fi
fi

set -f   # stream URL contains ? and * -- no globbing
VURL=$(video_url)
GV=$(gv_host)
TARGETS="https://www.youtube.com/
https://i.ytimg.com/vi/aqz-KE-bpKQ/maxresdefault.jpg
https://youtubei.googleapis.com/generate_204
https://$GV/generate_204
${VURL:-nourl://videoplayback}"

printf '{"args":"%s","gv":"%s","results":[' "$(json_esc "$ARGS")" "$GV"
first=1; ok=0; total=0
for url in $TARGETS; do
	total=$((total+1))
	host=${url#https://}; host=${host%%/*}
	ip=$(resolve "$host")
	if [ -z "$ip" ]; then
		r="000 0 0 0 6"
	else
		case "$url" in */videoplayback*) range="-r 0-2000000" ;; *) range= ;; esac
		r=$(asnobody /usr/bin/curl -s -o /dev/null $range \
			--local-port $PORTS --connect-timeout 5 -m $TIMEOUT --tlsv1.3 \
			--resolve "$host:443:$ip" \
			-w '%{http_code} %{size_download} %{speed_download} %{time_appconnect} %{exitcode}' \
			"$url" 2>/dev/null)
	fi
	set -- $r
	code=$(num "$1"); size=$(num "$2"); speed=$(num "$3"); tls=$(num "$4"); ec=$(num "${5:-99}")
	pass=false
	# exit 0 = whole body received; 4xx/5xx still means TLS got past the DPI
	[ "$ec" = 0 ] && [ "$code" != 0 ] && [ "$code" != 000 ] && pass=true
	# for the stream itself only real data counts
	case "$url" in */videoplayback*)
		[ "$code" = 206 ] || [ "$code" = 200 ] || pass=false
		url="https://$host/videoplayback" ;;
	esac
	$pass && ok=$((ok+1))
	[ $first = 1 ] || printf ','
	first=0
	printf '{"url":"%s","ip":"%s","code":"%s","size":%s,"speed":%s,"tls":%s,"exit":%s,"ok":%s}' \
		"$url" "$ip" "$code" "${size%.*}" "${speed%.*}" "$tls" "$ec" "$pass"
done
printf '],"ok":%d,"total":%d}\n' $ok $total
