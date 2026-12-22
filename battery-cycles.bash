#!/bin/bash
set -euo pipefail

if [ "$(uname)" != "Darwin" ]; then
	echo "Error: this script only runs on macOS."
	exit 1
fi

# ioreg indents nested entries with "|" as well as spaces.
cycle_count=$(ioreg -r -c AppleSmartBattery | awk -F'= ' '!found && /^[[:space:]|]*"CycleCount"[[:space:]]*=/ {print $2; found = 1}')

if [ -z "$cycle_count" ]; then
	echo "Error: could not read battery cycle count."
	exit 1
fi

echo "Cycle Count: $cycle_count"
