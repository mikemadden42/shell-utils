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

# Mirrors the Antigravity desktop app builds. The app updates itself with
# electron-updater's generic provider: it reads latest-<arch>-<os>.yml from the
# auto-updater's /manifest/ path, which lists the artifact to fetch with its
# SHA512 and size. This walks every platform manifest and downloads each
# artifact into antigravity-desktop-<version>/, verifying it against both.
#
# Those artifacts are the update payloads: the macOS .zip (the .app, not the
# .dmg), the x64 Linux .AppImage, and the Windows .exe installer. The download
# page's Linux .tar.gz builds and the arm64 .AppImage sit next to them in the
# same release directory but are listed in no manifest, so they are mirrored
# too, checked only against the size the server reports (and, for the
# tarballs, by decompressing them). The macOS .dmg is left out: the .zip
# carries the same app with a published checksum.
#
# The manifests only ever describe the current latest release, so this always
# mirrors latest.

BASE_URL="${ANTIGRAVITY_DESKTOP_BASE_URL:-https://antigravity-hub-auto-updater-974169037036.us-central1.run.app}"

# Platform manifests to mirror. There is no index endpoint, so this list is
# the namespace the app itself requests: its update channel is
# latest-<process.arch>, to which electron-updater appends -mac or -linux, and
# the app appends -win on Windows.
#
# arm64-linux 404s today; its AppImage is picked up from EXTRAS below instead.
# It is listed anyway so that a manifest, once one appears, supplies the
# checksum.
PLATFORMS=(
	arm64-mac
	x64-mac
	x64-linux
	arm64-linux
	x64-win
	arm64-win
)

# Builds no manifest lists, as "<platform> <path under the release directory>".
# One is skipped when a manifest already supplied that file with a checksum.
EXTRAS=(
	"x64-linux linux-x64/Antigravity.tar.gz"
	"arm64-linux linux-arm/Antigravity.tar.gz"
	"arm64-linux linux-arm/Antigravity.AppImage"
)

usage() {
	cat <<'EOF'
Usage: download-antigravity-desktop.bash

Download the latest release of the Antigravity desktop app builds into
antigravity-desktop-<version>/, each file checked against the SHA512 and
size its update manifest publishes, or for builds no manifest lists, the
size the server reports. It takes no arguments.

Environment overrides: ANTIGRAVITY_DESKTOP_BASE_URL
EOF
}

if (($#)); then
	case "$1" in
	-h | --help)
		usage
		exit 0
		;;
	*)
		printf 'Error: unexpected argument '\''%s'\''.\n\n' "$1" >&2
		usage >&2
		exit 1
		;;
	esac
fi

for required in curl base64 od gzip; do
	command -v "$required" >/dev/null ||
		{
			echo "Error: required command not found: ${required}" >&2
			exit 1
		}
done

if command -v sha512sum >/dev/null; then
	sha512=(sha512sum)
	sha_style=coreutils
elif command -v shasum >/dev/null; then
	sha512=(shasum -a 512)
	sha_style=coreutils
elif command -v openssl >/dev/null; then
	sha512=(openssl dgst -sha512)
	sha_style=openssl
else
	echo "Error: sha512sum, shasum, or openssl is required." >&2
	exit 1
fi

sha512_of() {
	local out
	out="$("${sha512[@]}" "$1")" || return 1
	if [[ $sha_style == openssl ]]; then
		# "SHA2-512(file)= <hex>" -> "<hex>"
		out="${out##*=}"
		printf '%s' "${out# }"
	else
		printf '%s' "${out%% *}"
	fi
}

size_of() {
	wc -c <"$1" | tr -d ' '
}

# The only check available for a build without a checksum beyond its size: a
# tarball must decompress cleanly. An AppImage has no such test.
intact() {
	case "$1" in
	*.tar.gz) gzip -t "$1" 2>/dev/null ;;
	*) return 0 ;;
	esac
}

# electron-updater manifests carry the SHA512 base64-encoded; sha512sum and
# SHA512SUMS.txt use hex.
base64_to_hex() {
	printf '%s' "$1" | base64 -d 2>/dev/null | od -An -v -tx1 | tr -d ' \n'
}

# Prints "url sha512 size" for each entry of the manifest's files list. The
# manifests are flat electron-builder YAML, so this reads them line by line
# rather than requiring a YAML parser.
manifest_files() {
	awk '
		function flush() { if (url != "") print url, sha, size; url = sha = size = "" }
		/^files:/ { in_files = 1; next }
		/^[^ ]/ { flush(); in_files = 0 }
		!in_files { next }
		/^  - url: / { flush(); url = $3; next }
		/^    sha512: / { sha = $2; next }
		/^    size: / { size = $2; next }
		END { flush() }
	' <<<"$1"
}

listed() {
	local seen
	# Bash before 4.4 calls an empty array unbound under set -u.
	((${#files[@]})) || return 1
	for seen in "${files[@]}"; do
		[[ $seen == "$1" ]] && return 0
	done
	return 1
}

# Resolve every manifest first so the output directory can be named for the
# version before any large download starts. An empty digest marks a build
# with no upstream checksum.
VERSION=""
plats=() urls=() digests=() sizes=() files=()
echo "Fetching manifests from ${BASE_URL}..."
for platform in "${PLATFORMS[@]}"; do
	manifest_url="$BASE_URL/manifest/latest-${platform}.yml"
	if ! response="$(metadata_curl "$manifest_url" -sSL --connect-timeout 10 --max-time 30 --write-out $'\n%{http_code}')"; then
		echo "Error: could not fetch manifest for ${platform}." >&2
		exit 1
	fi
	status="${response##*$'\n'}"
	if [[ $status == 404 && $platform == arm64-linux ]]; then
		echo "  [${platform}] manifest unavailable (HTTP 404), skipping"
		continue
	fi
	if [[ $status != 200 ]]; then
		echo "Error: manifest for ${platform} returned HTTP ${status}." >&2
		exit 1
	fi
	manifest="${response%$'\n'*}"
	# The Windows manifests are served with CRLF line endings.
	manifest="${manifest//$'\r'/}"
	ver="$(sed -n 's/^version: *//p' <<<"$manifest" | head -n 1)"
	entries="$(manifest_files "$manifest")"
	if [[ -z $entries ]]; then
		echo "Error: manifest for ${platform} lists no files." >&2
		exit 1
	fi
	if [[ ! $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9._+-]+)?$ ]]; then
		echo "Error: bad version '${ver}' for ${platform}." >&2
		exit 1
	fi
	if [[ -z $VERSION ]]; then
		VERSION="$ver"
	elif [[ $ver != "$VERSION" ]]; then
		echo "Error: ${platform} version ${ver} differs from ${VERSION}; retry after the rollout." >&2
		exit 1
	fi

	while read -r url sha size; do
		if [[ $url != https://* ]]; then
			echo "Error: refusing non-HTTPS URL for ${platform}: ${url}" >&2
			exit 1
		fi
		digest="$(base64_to_hex "$sha")"
		if [[ ! $digest =~ ^[0-9a-f]{128}$ ]]; then
			echo "Error: bad sha512 for ${platform}." >&2
			exit 1
		fi
		if [[ ! $size =~ ^[0-9]+$ ]]; then
			echo "Error: bad size for ${platform}." >&2
			exit 1
		fi

		case "$url" in
		*.zip) ext=".zip" ;;
		*.AppImage) ext=".AppImage" ;;
		*.exe) ext=".exe" ;;
		*.dmg) ext=".dmg" ;;
		*) ext="" ;;
		esac
		file="antigravity-desktop-${VERSION}-${platform}${ext}"
		if listed "$file"; then
			echo "Error: conflicting mirror filename: ${file}." >&2
			exit 1
		fi

		plats+=("$platform")
		urls+=("$url")
		digests+=("$digest")
		sizes+=("$size")
		files+=("$file")
	done <<<"$entries"
done

if [[ -z $VERSION ]]; then
	echo "Error: no usable manifests found." >&2
	exit 1
fi

# Every manifest URL is <release>/<platform dir>/<file>, and the release
# directory is named <version>-<build id>.
release_url="${urls[0]%/*}"
release_url="${release_url%/*}"
if [[ $release_url != https://* || ${release_url##*/} != "${VERSION}-"* ]]; then
	echo "Error: unexpected artifact URL ${urls[0]}." >&2
	exit 1
fi

for extra in "${EXTRAS[@]}"; do
	read -r platform path <<<"$extra"
	name="${path##*/}"
	file="antigravity-desktop-${VERSION}-${platform}.${name#*.}"
	listed "$file" && continue
	url="$release_url/$path"
	if ! response="$(curl -sSIL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 30 --write-out $'\n%{http_code}' --url "$url")"; then
		echo "Error: could not reach ${platform} ${name}." >&2
		exit 1
	fi
	status="${response##*$'\n'}"
	if [[ $status == 404 ]]; then
		echo "  [${platform}] ${name} unavailable (HTTP 404), skipping"
		continue
	fi
	if [[ $status != 200 ]]; then
		echo "Error: ${platform} ${name} returned HTTP ${status}." >&2
		exit 1
	fi
	headers="${response%$'\n'*}"
	# With redirects there is one header block per hop; the last is the file's.
	size="$(tr -d '\r' <<<"$headers" | awk '/^HTTP\// { n = "" } tolower($1) == "content-length:" { n = $2 } END { print n }')"
	if [[ ! $size =~ ^[0-9]+$ ]]; then
		echo "Error: no size reported for ${url}." >&2
		exit 1
	fi

	plats+=("$platform")
	urls+=("$url")
	digests+=("")
	sizes+=("$size")
	files+=("$file")
done

echo "Version ${VERSION} (${#files[@]} artifacts)"

outdir="antigravity-desktop-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="antigravity-desktop-${VERSION}-SHA512SUMS.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

check_mirror_names "$sums_file" "${files[@]}"
for i in "${!files[@]}"; do
	file="${files[i]}"
	url="${urls[i]}"
	digest="${digests[i]}"
	size="${sizes[i]}"
	echo "[${plats[i]}] ${file} ($((size / 1048576)) MiB)"

	# Skip only when the existing file already matches the advertised digest,
	# or, without one, the advertised size and the integrity check.
	complete=0
	if [[ ! -f $file ]]; then
		:
	elif [[ -n $digest ]]; then
		if [[ "$(size_of "$file")" == "$size" && "$(sha512_of "$file")" == "$digest" ]]; then
			complete=1
		fi
	elif [[ "$(size_of "$file")" == "$size" ]] && intact "$file"; then
		complete=1
	fi
	if ((complete)); then
		echo "  already complete, skipping"
		actual="$(sha512_of "$file")"
		printf '%s  %s\n' "$actual" "$file" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		--url "$url" -o "$part"

	actual_size="$(size_of "$part")"
	if [[ $actual_size != "$size" ]]; then
		echo "Error: size mismatch for ${file}: expected ${size}, got ${actual_size}." >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	actual="$(sha512_of "$part")"
	if [[ -n $digest ]]; then
		if [[ $actual != "$digest" ]]; then
			echo "Error: checksum mismatch for ${file}" >&2
			echo "  expected ${digest}" >&2
			echo "  actual   ${actual}" >&2
			echo "  re-run to download it fresh." >&2
			exit 1
		fi
		echo "  verified sha512"
	elif ! intact "$part"; then
		echo "Error: ${file} does not decompress cleanly." >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	elif [[ $file == *.tar.gz ]]; then
		echo "  size matched and gzip test passed; no upstream checksum to verify"
	else
		echo "  size matched; no upstream checksum to verify"
	fi
	printf '%s  %s\n' "$actual" "$file" >>"$sums_path"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA512 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
