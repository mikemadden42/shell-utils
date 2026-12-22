#!/usr/bin/env bash
set -euo pipefail

if [ "$(uname -s)" != Linux ]; then
	echo "Error: this script only runs on Linux." >&2
	exit 1
fi

out_dir="${1:-$HOME}"
dpkg_out="$out_dir/dpkg_history.log"
apt_out="$out_dir/apt_history.log"

cat_log() {
	local f="$1"
	case "$f" in
	*.gz) gzip -dc -- "$f" ;;
	*.xz) xz -dc -- "$f" ;;
	*.zst) zstd -dc -- "$f" ;;
	*) cat -- "$f" ;;
	esac
}

# Print matching files oldest->newest by mtime.
# (Uses find so we don't rely on ls parsing.)
sorted_logs() {
	local dir="$1" pattern="$2"
	find "$dir" -maxdepth 1 -type f -name "$pattern" -printf '%T@ %p\n' |
		sort -n |
		awk '{print $2}'
}

# Concatenate the matching logs, oldest first. This reads the list straight
# from sorted_logs rather than into an array: Bash before 4.4 treats an empty
# array as unbound under set -u, and Bash 3.2 has no mapfile.
cat_logs() {
	local f
	while IFS= read -r f; do
		cat_log "$f"
	done < <(sorted_logs "$1" "$2")
}

# --- DPKG history ---
cat_logs /var/log 'dpkg.log*' 2>/dev/null |
	awk '$3 ~ /^(install|upgrade|remove|purge)$/ {print}' \
		>"$dpkg_out"

# --- APT history ---
cat_logs /var/log/apt 'history.log*' 2>/dev/null >"$apt_out"

printf 'Wrote:\n  %s\n  %s\n' "$dpkg_out" "$apt_out"
