#!/bin/sh
set -eu

# Runs "git pull --rebase" in every git repository directly under the current
# directory, skipping anything that is not one, and reports the repositories
# whose pull failed.

command -v git >/dev/null || {
	echo "Error: required command not found: git" >&2
	exit 1
}

failed=""
for i in *; do
	# .git is a directory in a clone, and a file in a worktree or submodule.
	[ -d "$i" ] && [ -e "$i/.git" ] || continue
	printf "####\n%s\n" "$i"
	git -C "$i" pull --rebase || failed="$failed $i"
done

if [ -n "$failed" ]; then
	echo "Error: git pull failed in:$failed" >&2
	exit 1
fi
