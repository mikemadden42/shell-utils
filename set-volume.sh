#!/bin/sh

# Sets the macOS output volume, 0 to 100.

case "$1" in
'' | *[!0-9]*)
	echo "usage: $0 <0-100>" >&2
	exit 1
	;;
esac
if [ "$1" -gt 100 ]; then
	echo "usage: $0 <0-100>" >&2
	exit 1
fi

osascript -e "set volume output volume $1"
