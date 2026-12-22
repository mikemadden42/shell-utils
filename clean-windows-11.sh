#!/bin/sh
set -eu

# Define directories
directories="Desktop Documents Downloads Movies Music Pictures"

# Loop through each directory
for d in $directories; do
	# Check if the directory exists
	if [ -d "$d" ]; then
		# Remove specific files
		if [ -f "$d/desktop.ini" ]; then
			rm "$d/desktop.ini"
		fi
		# Remove specific directories
		if [ -d "$d/\$RECYCLE.BIN" ]; then
			rm -rf "$d/\$RECYCLE.BIN"
		fi
	fi
done

# Remove a specific file, if it exists
if [ -f "Desktop/Windows 11" ]; then
	unlink "Desktop/Windows 11"
fi
