#!/usr/bin/env bash

# Use the same comparison on case-sensitive and case-insensitive filesystems.
check_mirror_names() {
	printf '%s\n' "$@" | LC_ALL=C awk '
		seen[tolower($0)]++ {
			print "Error: conflicting mirror filename: " $0 "."
			bad = 1
		}
		END { exit bad }
	' >&2
}

# Serialize verification and publication in a shared destination directory.
lock_mirror() {
	local stage=$1
	if [[ -e .mirror-lock || -L .mirror-lock ]] || ! ln -sn "$stage" .mirror-lock; then
		echo "Error: mirror is locked by another run (.mirror-lock)." >&2
		return 1
	fi
}

cleanup_mirror_stage() {
	local stage=$1
	shift
	if [[ -f "$stage/.backup/.publishing" ]]; then
		echo "Error: publication was interrupted; recovery files are in $stage/.backup." >&2
	else
		if [[ -L .mirror-lock && "$(readlink .mirror-lock)" == "$stage" ]]; then
			rm -f .mirror-lock
		fi
		rm -rf "$stage"
	fi
	if (($#)); then
		rm -rf "$@"
	fi
}

# Keep the previous mirror intact until all downloads have been verified.
# The arguments after the staging directory are staged checksum paths and
# their destination basenames, in pairs.
publish_mirror() {
	local stage=$1 source name i index
	shift
	local -a sources=() names=() saved=() installed=()
	local backup="$stage/.backup"

	for source in "$stage"/*; do
		[[ -f $source ]] || continue
		sources+=("$source")
		names+=("${source##*/}")
	done
	local artifact_count="${#sources[@]}"
	while (($#)); do
		sources+=("$1")
		names+=("$2")
		shift 2
	done

	check_mirror_names "${names[@]}" || return 1
	for name in "${names[@]}"; do
		if [[ -d $name ]]; then
			echo "Error: destination is a directory: ${name}." >&2
			return 1
		fi
	done

	mkdir "$backup" || return 1
	: >"$backup/.publishing" || return 1
	# Back up checksum lists first, so a partially published mirror never
	# advertises the previous checksum list.
	for ((i = ${#names[@]} - 1; i >= 0; i--)); do
		name="${names[i]}"
		if [[ -e $name || -L $name ]]; then
			if ! mv -f "$name" "$backup/"; then
				break
			fi
			saved+=("$i")
		fi
	done
	if ((i < 0)); then
		for i in "${!sources[@]}"; do
			if ! mv -f "${sources[i]}" "${names[i]}"; then
				break
			fi
			installed+=("${names[i]}")
		done
		if ((${#installed[@]} == ${#sources[@]})); then
			rm -f "$backup/.publishing"
			return 0
		fi
	fi

	# Roll back a failed publication, restoring artifacts before their records.
	local rollback_failed=false
	for ((i = ${#installed[@]} - 1; i >= 0; i--)); do
		rm -f "${installed[i]}" || rollback_failed=true
	done
	for ((i = ${#saved[@]} - 1; i >= 0; i--)); do
		index="${saved[i]}"
		# If an artifact could not be restored, leave its old checksum
		# records in the recovery directory rather than advertising them.
		if $rollback_failed && ((index >= artifact_count)); then
			continue
		fi
		mv -f "$backup/${names[index]}" . || rollback_failed=true
	done
	if $rollback_failed; then
		echo "Error: rollback failed; recovery files are in ${backup}." >&2
	else
		rm -f "$backup/.publishing"
	fi
	echo "Error: could not publish the mirror." >&2
	return 1
}
