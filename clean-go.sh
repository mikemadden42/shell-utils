#!/bin/sh
set -eu

command -v go >/dev/null || {
	echo "Error: required command not found: go" >&2
	exit 1
}

echo "Cleaning cache..."
go clean -cache
echo "Cleaning modcache..."
go clean -modcache
echo "Cleaning testcache..."
go clean -testcache
echo "Cleaning fuzzcache..."
go clean -fuzzcache
