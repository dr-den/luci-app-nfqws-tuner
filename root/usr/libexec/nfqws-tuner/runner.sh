#!/bin/sh
# Background test queue for luci-app-nfqws-tuner.
# Reads $D/jobs (lines: "<section-id><TAB><args>"), writes $D/res/<id>.json.
D=/tmp/nfqws-tuner
mkdir -p $D/res
TAB=$(printf '\t')
while IFS="$TAB" read -r id args; do
	[ -n "$id" ] || continue
	echo "$id" > $D/current
	r=$(/usr/libexec/nfqws-tuner/test.sh "$args")
	[ -n "$r" ] || r='{"error":"no output from test"}'
	printf '%s\n' "$r" > $D/res/$id.json
	echo "$(date +%s)" > $D/res/$id.ts
	# drop the finished job from the queue so status shows what is left
	sed -i "1d" $D/jobs
done < $D/jobs.run
rm -f $D/current $D/runner.pid $D/jobs $D/jobs.run
