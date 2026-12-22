#!/bin/bash
set -euo pipefail

SYSTEM=$(uname -s)

if [ "$SYSTEM" == "Linux" ]; then
	TOOLS="gcc g++ clang clang++ make cmake git perl python3"
else
	TOOLS="clang clang++ make cmake git perl python3 swift"
fi

for i in $TOOLS; do
	if command -v "$i" >/dev/null; then
		"$i" --version 2>&1 || true
	else
		echo "$i: not installed"
	fi
	echo
done >~/devtools.txt
