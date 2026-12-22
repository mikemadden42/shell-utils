#!/bin/sh
set -eu

if [ "$(uname -s)" != Darwin ]; then
	echo "Error: this script only runs on macOS." >&2
	exit 1
fi

command -v pmset >/dev/null || {
	echo "Error: required command not found: pmset" >&2
	exit 1
}

pmset -g batt
