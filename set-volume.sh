#!/bin/sh
set -eu

# Sets the macOS output volume, 0 to 100.

if [ "$(uname -s)" != Darwin ]; then
	echo "Error: this script only runs on macOS." >&2
	exit 1
fi

command -v osascript >/dev/null || {
	echo "Error: required command not found: osascript" >&2
	exit 1
}

case "${1-}" in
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
