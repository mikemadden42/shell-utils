#!/bin/sh
set -eu

if [ "$(uname -s)" != Linux ]; then
	echo "Error: this script only runs on Linux." >&2
	exit 1
fi

command -v cdrdao >/dev/null || {
	echo "Error: required command not found: cdrdao" >&2
	exit 1
}

if [ ! -e /dev/sr0 ]; then
	echo "Error: no optical drive at /dev/sr0." >&2
	exit 1
fi

if [ -z "${1-}" ]; then
	echo "usage: $0 <filename.toc>"
	exit 1
fi

if [ ! -f "$1" ]; then
	echo "Error: file $1 does not exist."
	exit 1
fi

cdrdao write --eject --device /dev/sr0 --driver generic-mmc-raw "$1"
