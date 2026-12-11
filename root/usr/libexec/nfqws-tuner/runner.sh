#!/bin/sh
# Background test queue for luci-app-nfqws-tuner.
# Reads $D/jobs.run (lines: "<section-id><TAB><args>"), writes $D/res/<id>.json.
D=/tmp/nfqws-tuner
mkdir -p $D/res
TAB=$(printf '\t')

# Pass current QUIC UDP args when quic_mode=bypass (except for _baseline test)
QMODE=$(uci -q get nfqws.main.quic_mode)
UDP=$(uci -q get nfqws.main.udp_args)
if [ -z "$QMODE" ]; then
	[ -n "$UDP" ] && QMODE="bypass" || QMODE="off"
fi
[ "$QMODE" = "bypass" ] && UDP=${UDP:-"--filter-udp=443 --dpi-desync=fake --dpi-desync-repeats=6 --dpi-desync-fake-quic=/usr/share/nfqws-tuner/fake/quic_initial_www_google_com.bin"}

while IFS="$TAB" read -r id args; do
	[ -n "$id" ] || continue
	echo "$id" > $D/current
	if [ "$id" != "_baseline" ] && [ "$QMODE" = "bypass" ]; then
		r=$(NFQT_UDP_ARGS="$UDP" NFQT_TEST_QUIC=1 /usr/libexec/nfqws-tuner/test.sh "$args")
	elif [ "$id" = "_baseline" ] && [ "$QMODE" = "bypass" ]; then
		r=$(NFQT_TEST_QUIC=1 /usr/libexec/nfqws-tuner/test.sh "$args")
	else
		r=$(/usr/libexec/nfqws-tuner/test.sh "$args")
	fi
	[ -n "$r" ] || r='{"error":"no output from test"}'
	printf '%s\n' "$r" > $D/res/$id.json
	echo "$(date +%s)" > $D/res/$id.ts
	# drop the finished job from the queue so status shows what is left
	sed -i "1d" $D/jobs
done < $D/jobs.run
rm -f $D/current $D/runner.pid $D/jobs $D/jobs.run
