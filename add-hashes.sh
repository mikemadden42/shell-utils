#!/bin/sh
set -eu

command -v sha256sum >/dev/null || {
	echo "Error: required command not found: sha256sum" >&2
	exit 1
}

failed=0
for i in *.tar *.tgz *.txz *.zip; do
	[ -e "$i" ] || continue
	if [ ! -f "$i.sha256" ]; then
		echo "Creating sha256 for '$i'..."
		# Remove a partial .sha256, so a later run tries the file again.
		if ! sha256sum "$i" >"$i.sha256"; then
			rm -f "$i.sha256"
			failed=1
		fi
	fi
done
exit "$failed"
