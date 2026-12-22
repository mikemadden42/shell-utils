#!/bin/sh
set -eu

if ! command -v dpkg >/dev/null; then
	echo "Error: this script needs Debian or Ubuntu (dpkg not found)." >&2
	exit 1
fi

# dpkg -l still lists the rest, and exits 1, when some are not installed.
dpkg -l \
	acpi \
	apt \
	aptitude \
	bash \
	code \
	coreutils \
	diffutils \
	dpkg \
	findutils \
	gawk \
	git \
	google-chrome-stable \
	grep \
	htop \
	mount \
	perl \
	python3 \
	ripgrep \
	rsync \
	ruby \
	screen \
	sed \
	silversearcher-ag \
	slack-desktop \
	sudo \
	vim \
	zoom \
	zsh
