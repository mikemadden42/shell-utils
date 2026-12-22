#!/bin/sh
set -eu

# Reads a CD from /dev/sr0 into <name>.bin and <name>.toc.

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
	echo "usage: $0 <name>"
	exit 1
fi

for f in "$1.bin" "$1.toc"; do
	if [ -e "$f" ]; then
		echo "Error: $f already exists; pick another name or remove it."
		exit 1
	fi
done

cdrdao read-cd --read-raw --datafile "$1.bin" --device /dev/sr0 --driver generic-mmc-raw "$1.toc"
