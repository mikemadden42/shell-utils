#!/bin/sh

command -v sha256sum >/dev/null || {
	echo "Error: required command not found: sha256sum" >&2
	exit 1
}

for i in *.tar *.tgz *.txz *.zip; do
	[ -e "$i" ] || continue
	if [ ! -f "$i.sha256" ]; then
		echo "Creating sha256 for '$i'..."
		sha256sum "$i" >"$i.sha256"
	fi
done
