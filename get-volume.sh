#!/bin/sh
set -eu

if [ "$(uname -s)" != Darwin ]; then
	echo "Error: this script only runs on macOS." >&2
	exit 1
fi

command -v osascript >/dev/null || {
	echo "Error: required command not found: osascript" >&2
	exit 1
}

osascript -e "output volume of (get volume settings)"
