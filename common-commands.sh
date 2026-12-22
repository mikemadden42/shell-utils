#!/bin/sh
set -eu

# Prints the 20 commands used most often, from a shell history file: the one
# given as an argument, else $HISTFILE, else ~/.zsh_history or
# ~/.bash_history for your login shell. (Running "history" here would not
# work: a script's shell starts with an empty history.)
#
# Usage: common-commands.sh [HISTFILE]

hist="${1:-${HISTFILE:-}}"
if [ -z "$hist" ]; then
	case "$(basename "${SHELL:-}")" in
	zsh) hist="$HOME/.zsh_history" ;;
	bash) hist="$HOME/.bash_history" ;;
	*)
		for f in "$HOME/.zsh_history" "$HOME/.bash_history"; do
			if [ -f "$f" ]; then
				hist="$f"
				break
			fi
		done
		;;
	esac
fi
if [ -z "$hist" ] || [ ! -r "$hist" ]; then
	echo "Error: no readable history file found${hist:+ at $hist}; pass one as an argument." >&2
	exit 1
fi

# zsh's extended format prefixes each entry with ": <time>:<duration>;", bash
# can write "#<time>" lines before entries, and a line ending in a backslash
# continues onto the next, which is not a command of its own.
LC_ALL=C awk '
	cont { cont = /\\$/; next }
	/^#[0-9]+$/ { next }
	{
		sub(/^: [0-9]+:[0-9]+;/, "")
		cont = /\\$/
		if ($1 != "") print $1
	}
' "$hist" | sort | uniq -c | sort -rn | head -20
