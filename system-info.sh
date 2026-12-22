#!/bin/sh
set -eu

if [ "$(uname -s)" != Linux ]; then
	echo "Error: this script only runs on Linux." >&2
	exit 1
fi

for cmd in sudo dmidecode inxi; do
	command -v "$cmd" >/dev/null || {
		echo "Error: required command not found: $cmd" >&2
		exit 1
	}
done

for i in baseboard-manufacturer system-version system-product-name chassis-type system-serial-number bios-release-date bios-version; do
	echo "$i : $(sudo dmidecode -s $i)"
done
echo

sudo inxi -M
