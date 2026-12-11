#!/bin/sh
# Run test.sh for every "name|args" line of a file; JSON lines to stdout.
f=${1:-/usr/share/nfqws-tuner/strategies.txt}
grep -vE '^\s*(#|$)' "$f" | while IFS='|' read -r name args; do
	r=$(/usr/libexec/nfqws-tuner/test.sh "$args")
	printf '{"name":"%s","r":%s}\n' "$name" "${r:-null}"
done
