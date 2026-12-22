#!/bin/sh
set -eu

command -v pip >/dev/null || {
	echo "Error: required command not found: pip" >&2
	exit 1
}

echo "pip cache info..."
pip cache info
echo "pip cache list..."
pip cache list
echo "pip cache purge..."
pip cache purge
echo "pip cache info..."
pip cache info
