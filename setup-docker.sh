#!/bin/sh
set -eu

# Installs Docker Engine from Docker's apt repository on Ubuntu or Debian
# (and derivatives that name their Ubuntu base), following
# https://docs.docker.com/engine/install/ubuntu/ and .../debian/ and
# https://docs.docker.com/engine/install/linux-postinstall/.
#
# The repository key goes in /etc/apt/keyrings and is named by Signed-By in
# a deb822 source, rather than apt-key, which current apt no longer has. The
# key is checked against Docker's published fingerprint before it is trusted.

DOCKER_KEY_FINGERPRINT=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
KEYRING=/etc/apt/keyrings/docker.asc
SOURCE=/etc/apt/sources.list.d/docker.sources

fail() {
	echo "Error: $*" >&2
	exit 1
}

[ -r /etc/os-release ] || fail "/etc/os-release not found; this needs Ubuntu or Debian."
# shellcheck disable=SC1091
. /etc/os-release
if [ "${ID-}" = ubuntu ] || [ -n "${UBUNTU_CODENAME-}" ]; then
	distro=ubuntu
	suite="${UBUNTU_CODENAME:-${VERSION_CODENAME-}}"
elif [ "${ID-}" = debian ]; then
	distro=debian
	suite="${VERSION_CODENAME-}"
else
	fail "unsupported distribution '${ID-unknown}'; this needs Ubuntu or Debian."
fi
[ -n "$suite" ] || fail "could not determine the ${distro} release codename."
arch="$(dpkg --print-architecture)"

# Remove unofficial packages that conflict with Docker's own, where installed.
conflicts=""
for pkg in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
	if dpkg-query -W -f '${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
		conflicts="$conflicts $pkg"
	fi
done
if [ -n "$conflicts" ]; then
	echo "Removing conflicting packages:${conflicts}"
	# shellcheck disable=SC2086 # word-split the package list
	sudo apt-get remove -y $conflicts
fi

sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg

# Fetch the key to a temporary file and check its fingerprint before
# installing it where apt will trust it.
tmp_key="$(mktemp)"
trap 'rm -f "$tmp_key"' EXIT
curl -fsSL --proto '=https' --tlsv1.2 "https://download.docker.com/linux/${distro}/gpg" -o "$tmp_key"
fingerprints="$(gpg --show-keys --with-colons "$tmp_key" | awk -F: '$1 == "fpr" { print $10 }')"
case "$fingerprints" in
*"$DOCKER_KEY_FINGERPRINT"*) ;;
*) fail "Docker's repository key does not have the expected fingerprint ${DOCKER_KEY_FINGERPRINT}." ;;
esac
sudo install -m 0755 -d /etc/apt/keyrings
sudo install -m 0644 "$tmp_key" "$KEYRING"

sudo tee "$SOURCE" >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/${distro}
Suites: ${suite}
Components: stable
Architectures: ${arch}
Signed-By: ${KEYRING}
EOF

sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

sudo systemctl enable --now docker

# Let the current user run docker without sudo (effective after logging in
# again, or in a shell started with "newgrp docker").
sudo usermod -aG docker "$USER"
getent group docker
echo "Docker is installed. Log out and back in to use docker without sudo."
