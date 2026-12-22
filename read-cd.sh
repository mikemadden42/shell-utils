#!/bin/sh

# Reads a CD from /dev/sr0 into <name>.bin and <name>.toc.

if [ "$1" = "" ]; then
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
