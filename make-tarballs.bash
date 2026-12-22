#!/bin/bash
set -euo pipefail

# Makes ~/<name>.tar.gz of each directory in the current directory, with
# spaces in the name turned into dashes. An existing tarball is never
# overwritten; remove it first to remake it. Exits 1 if any tarball was
# skipped or failed.

status=0
found=false
for dir in */; do
	# With no subdirectories the pattern stays a literal "*/".
	[[ -d $dir ]] || continue
	found=true
	name="${dir%/}"
	tarball="$HOME/${name// /-}.tar.gz"

	# Two names can map to one tarball ("a b" and "a-b"), and an earlier run
	# may have left one; either way, keep what is there.
	if [[ -e $tarball ]]; then
		echo "Skipping ${name}: ${tarball} already exists." >&2
		status=1
		continue
	fi

	# Create the tarball with compression and verbose output
	if ! tar -czvf "$tarball" "$dir"; then
		echo "Error: tar failed for ${name}; removing the partial ${tarball}." >&2
		rm -f "$tarball"
		status=1
	fi
done

if ! $found; then
	echo "No directories here to archive." >&2
	exit 1
fi
exit "$status"
