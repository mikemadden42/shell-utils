#!/bin/sh
set -eu

# Installs the latest Zoom desktop client on Debian or Ubuntu from Zoom's own
# .deb. Zoom runs no apt repository, so apt will not update it: run this
# again to upgrade. Zoom publishes the .deb for amd64 only.

URL="https://zoom.us/client/latest/zoom_amd64.deb"

fail() {
	echo "Error: $*" >&2
	exit 1
}

command -v apt-get >/dev/null || fail "this needs Debian or Ubuntu (apt-get not found)."
command -v curl >/dev/null || fail "curl is required."
arch="$(dpkg --print-architecture)"
[ "$arch" = amd64 ] || fail "Zoom publishes its .deb for amd64 only, not ${arch}."

# World-readable, so apt's unprivileged _apt user can read the package.
tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
chmod 755 "$tmp_dir"
deb="$tmp_dir/zoom_amd64.deb"

echo "Downloading ${URL}..."
curl -fL --progress-bar --proto '=https' --proto-redir '=https' --tlsv1.2 \
	--retry 3 --retry-delay 2 --connect-timeout 15 -o "$deb" "$URL"
# curl 8.14 can exit 0 on an HTTP error it does not retry, writing nothing.
[ -s "$deb" ] || fail "the download of ${URL} failed."
chmod 644 "$deb"

# Make sure it is really Zoom's package before handing it to apt as root.
package="$(dpkg-deb --field "$deb" Package 2>/dev/null)" ||
	fail "the download is not a valid .deb package."
[ "$package" = zoom ] || fail "the download is the '${package}' package, not zoom."
version="$(dpkg-deb --field "$deb" Version)"

echo "Installing zoom ${version}..."
# apt-get (unlike dpkg -i) also installs the package's dependencies.
sudo apt-get install -y "$deb"
