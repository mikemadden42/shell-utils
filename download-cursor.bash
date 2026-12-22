#!/usr/bin/env bash
set -euo pipefail

script_path="${BASH_SOURCE[0]}"
while [[ -L $script_path ]]; do
	link="$(readlink "$script_path")"
	if [[ $link == /* ]]; then
		script_path="$link"
	else
		script_path="$(dirname "$script_path")/$link"
	fi
done
# shellcheck source=mirror-common.bash
source "$(dirname "$script_path")/mirror-common.bash"

# Mirrors the Cursor Agent CLI ("cursor-agent") packages. The official
# installer at cursor.com/install detects the platform and downloads one
# agent-cli-package archive from downloads.cursor.com. This downloads the
# archive for every platform into cursor-agent-<version>/.
#
# Unlike the other mirrors here, Cursor publishes no checksums, manifest, or
# signatures for these archives -- the official installer pipes curl straight
# into tar. There is nothing upstream to verify against, so this records its
# own SHA256 sums and tests that each archive decompresses. Those sums attest
# to what was downloaded, not to what Cursor intended to publish.
#
# There is no version index either, so latest is resolved by reading the
# version the install script pins.
#
# Usage: download-cursor.bash [VERSION]   (VERSION defaults to latest)

if [[ ${1-} == -h || ${1-} == --help ]]; then
	print_script_help "$script_path"
	exit 0
fi

INSTALL_URL="${CURSOR_INSTALL_URL:-https://cursor.com/install}"
BASE_URL="${CURSOR_DOWNLOAD_BASE:-https://downloads.cursor.com/lab}"
VERSION_INPUT="${1:-${CURSOR_VERSION:-latest}}"

# Platforms to mirror. There is no index endpoint to enumerate. The install
# script only ever builds linux/darwin x {x64,arm64} and rejects every other
# uname; the Windows archives are published alongside them (as .zip) even
# though no official installer requests them.
PLATFORMS=(
	darwin/arm64
	darwin/x64
	linux/arm64
	linux/x64
	windows/arm64
	windows/x64
)

# gzip and unzip test each archive, the only integrity check there is.
for required in curl gzip unzip; do
	command -v "$required" >/dev/null ||
		{
			echo "Error: required command not found: ${required}" >&2
			exit 1
		}
done

if command -v sha256sum >/dev/null; then
	sha256=(sha256sum)
elif command -v shasum >/dev/null; then
	sha256=(shasum -a 256)
else
	echo "Error: sha256sum or shasum is required." >&2
	exit 1
fi

sha256_of() {
	local out
	out="$("${sha256[@]}" "$1")" || return 1
	printf '%s' "${out%% *}"
}

remote_size_of() {
	curl -fsSL -I --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 30 --url "$1" |
		awk '/^HTTP\// { size = "" } tolower($1) == "content-length:" { size = $2 } END { sub(/\r$/, "", size); print size }'
}

# With no upstream digest, decompressing is the only integrity signal there
# is: it catches truncation and corruption, though not substitution.
archive_ok() {
	case "$1" in
	*.tar.gz)
		gzip -t "$1" 2>/dev/null
		;;
	*.zip)
		unzip -tqq "$1" >/dev/null 2>&1
		;;
	*) return 0 ;;
	esac
}

# Resolve the version. The install script pins one, and is the only place it
# is published; every occurrence in it must agree.
version="$VERSION_INPUT"
if [[ $version == latest ]]; then
	echo "Resolving latest version from ${INSTALL_URL}..."
	install_script="$(metadata_curl "$INSTALL_URL" -fsSL --connect-timeout 10 --max-time 30)"
	found=()
	while IFS= read -r line; do
		found+=("$line")
	done < <(grep -oE '20[0-9]{2}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{6,40}' <<<"$install_script" | sort -u)
	if ((${#found[@]} != 1)); then
		echo "Error: expected one version in the install script, found ${#found[@]}." >&2
		exit 1
	fi
	version="${found[0]}"
fi
if [[ ! $version =~ ^20[0-9]{2}\.[0-9]{2}\.[0-9]{2}-[0-9a-f]{6,40}$ ]]; then
	echo "Error: invalid version '${VERSION_INPUT}'." >&2
	exit 1
fi
VERSION="$version"

echo "Downloading version ${VERSION} (${#PLATFORMS[@]} platforms)..."

outdir="cursor-agent-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="cursor-agent-${VERSION}-sha256sums.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

for platform in "${PLATFORMS[@]}"; do
	os="${platform%%/*}"
	arch="${platform##*/}"
	# Windows packages ship as .zip, the rest as .tar.gz.
	ext=".tar.gz"
	[[ $os == windows ]] && ext=".zip"
	url="${BASE_URL}/${VERSION}/${os}/${arch}/agent-cli-package${ext}"
	# Every platform ships the same asset basename, so the local name has to
	# carry the platform itself.
	file="cursor-agent-${VERSION}-${os}-${arch}${ext}"

	echo "[${os}/${arch}] ${file}"

	# No digest to compare against, so fall back to the advertised size, and
	# require the archive to still be readable before trusting it.
	if ! remote_size="$(remote_size_of "$url")" || [[ ! $remote_size =~ ^[0-9]+$ ]]; then
		echo "Error: no size reported for ${url}." >&2
		exit 1
	fi
	if [[ -f $file ]]; then
		local_size="$(wc -c <"$file" | tr -dc '0-9')"
		if [[ $local_size == "$remote_size" ]] && archive_ok "$file"; then
			echo "  already complete, skipping"
			actual="$(sha256_of "$file")"
			printf '%s  %s\n' "$actual" "$file" >>"$sums_path"
			continue
		fi
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		"$url" -o "$part"

	actual_size="$(wc -c <"$part" | tr -dc '0-9')"
	if [[ $actual_size != "$remote_size" ]]; then
		echo "Error: size mismatch for ${file}: expected ${remote_size}, got ${actual_size}." >&2
		exit 1
	fi
	if ! archive_ok "$part"; then
		echo "Error: ${file} did not decompress cleanly; the download may be corrupt." >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi

	digest="$(sha256_of "$part")"
	echo "  ok ${digest}"
	printf '%s  %s\n' "$digest" "$file" >>"$sums_path"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA256 sums written to ${outdir}/${sums_file}"
echo "Note: these are computed locally; Cursor publishes no upstream digests."
cat "$sums_file"
