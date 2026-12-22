#!/bin/sh
set -eu

if ! command -v apt >/dev/null; then
	echo "Error: this script needs Debian or Ubuntu (apt not found)." >&2
	exit 1
fi

sudo apt update && sudo apt dist-upgrade && sudo apt autoclean && sudo apt autoremove
