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

# Print the calling script's header comment, the block right after the line
# that sources this file, as its --help text.
print_script_help() {
	awk '
		!sourced { if (/mirror-common\.bash"$/) sourced = 1; next }
		/^#/ {
			if (printed) for (; blanks > 0; blanks--) print ""
			blanks = 0
			sub(/^# ?/, "")
			print
			printed = 1
			next
		}
		/^$/ { blanks++; next }
		{ exit }
	' "$1"
}

# HTTPS for remote sources; support explicit unauthenticated loopback mirrors.
mirror_protocols() {
	if [[ $1 == https://* ]]; then
		printf '=https'
	elif [[ $1 =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?(/|\?|$) ]]; then
		printf '=http,https'
	else
		return 1
	fi
}

metadata_curl() {
	local url=$1 protocols
	shift
	protocols="$(mirror_protocols "$url")" || {
		echo "Error: refusing non-HTTPS metadata URL: ${url}." >&2
		return 1
	}
	curl "$@" --proto "$protocols" --proto-redir '=https' --url "$url"
}

# Hold an advisory lock on a permanent file descriptor. The OS releases the
# lock when the last process with that descriptor exits, even after SIGKILL.
# Never unlink the guard file, since a competing process may have it open.
lock_mirror() {
	local stage=$1 old
	if [[ -L .mirror-guard || (-e .mirror-guard && ! -f .mirror-guard) ]]; then
		echo "Error: invalid mirror guard file (.mirror-guard)." >&2
		return 1
	fi
	exec 9>>.mirror-guard || return 1
	if command -v flock >/dev/null; then
		flock -n 9 || {
			echo "Error: mirror is locked by another run (.mirror-guard)." >&2
			return 1
		}
	elif command -v perl >/dev/null; then
		perl -MFcntl=:flock -e 'open my $fh, ">&=9" or die $!; exit(flock($fh, LOCK_EX | LOCK_NB) ? 0 : 1)' || {
			echo "Error: mirror is locked by another run (.mirror-guard)." >&2
			return 1
		}
	else
		echo "Error: flock or Perl is required to lock the mirror." >&2
		return 1
	fi

	# The symlink identifies recovery data, rather than owning the lock.
	# An older script without the advisory lock may still be running, so
	# only recover stages explicitly marked as using the guard.
	if [[ -L .mirror-lock ]]; then
		old="$(readlink .mirror-lock)" || return 1
		if [[ ! $old =~ ^(\./)?\.download\.[A-Za-z0-9]+$ || -L $old ]]; then
			echo "Error: unrecognized mirror lock target: ${old}." >&2
			return 1
		fi
		if [[ -e $old && ! -f "$old/.guarded" ]]; then
			echo "Error: legacy mirror lock; confirm no older run is active before removing .mirror-lock." >&2
			return 1
		fi
		if [[ -f "$old/.backup/.publishing" ]]; then
			echo "Error: publication was interrupted; recovery files are in $old/.backup." >&2
			return 1
		fi
		rm -rf "$old" || return 1
		rm -f .mirror-lock || return 1
	elif [[ -e .mirror-lock ]]; then
		echo "Error: invalid mirror lock (.mirror-lock)." >&2
		return 1
	fi
	: >"$stage/.guarded" || return 1
	ln -sn "$stage" .mirror-lock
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
	# A set of already verified files (such as Bun's downloads) may have no
	# staged artifacts or checksum lists to publish.
	(("${#names[@]}" > 0)) || return 0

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
