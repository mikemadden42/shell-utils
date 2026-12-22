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

# Mirrors the Cursor IDE installers the download page offers into
# cursor-ide-<version>/. The page asks cursor.com/api/download for each
# platform, which answers with the installer URL (and, on Linux, .deb and .rpm
# URLs) for the current release; this asks for every platform.
#
# Cursor publishes no checksums, so a download is checked against its length
# and its S3 ETag, which for these multipart uploads is the MD5 of the parts'
# MD5s. That catches truncation and corruption but not substitution, so the
# sha256sums.txt this writes is this mirror's own record, not an upstream
# attestation.
#
# The download API serves some installers under a GrokBuild- name; those are
# byte-identical copies of the Cursor- files (same length and ETag), so files
# are saved under cursor-ide-<version>-<platform> names either way.

API_URL="${CURSOR_DOWNLOAD_API:-https://cursor.com/api/download}"
TRACK="${CURSOR_RELEASE_TRACK:-stable}"

# Download API platform keys. Windows has a system-wide and a per-user
# installer for each architecture; darwin-universal runs on either Mac.
PLATFORMS=(
	darwin-arm64
	darwin-x64
	darwin-universal
	win32-x64
	win32-arm64
	win32-x64-user
	win32-arm64-user
	linux-x64
	linux-arm64
)

usage() {
	cat <<'EOF'
Usage: download-cursor-ide.bash

Download the latest release of the Cursor IDE installers into
cursor-ide-<version>/, each file checked against the length and S3 ETag the
server reports. It takes no arguments.

Environment overrides: CURSOR_DOWNLOAD_API, CURSOR_RELEASE_TRACK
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

for required in curl jq openssl dd; do
	command -v "$required" >/dev/null ||
		{
			echo "Error: required command not found: ${required}" >&2
			exit 1
		}
done

fail() {
	echo "Error: $*" >&2
	exit 1
}

# "SHA2-256(file)= <hex>" (OpenSSL) or "SHA256(file)= <hex>" (LibreSSL).
sha256_of() {
	local out
	out="$(openssl dgst -sha256 "$1")" || return 1
	printf '%s' "${out##* }"
}

size_of() {
	wc -c <"$1" | tr -d ' '
}

# Prints the S3 ETag of file $1 split into $2 parts of $3 MiB each: the MD5 of
# the concatenated binary MD5s of the parts, then -<parts>. A single-part
# upload's ETag is the plain MD5.
s3_etag() {
	local file=$1 parts=$2 part_mib=$3 k out
	if ((parts == 0)); then
		out="$(openssl dgst -md5 "$file")"
		printf '%s' "${out##* }"
		return
	fi
	out="$(for ((k = 0; k < parts; k++)); do
		dd if="$file" bs=1048576 skip=$((k * part_mib)) count="$part_mib" 2>/dev/null |
			openssl dgst -md5 -binary
	done | openssl dgst -md5)"
	printf '%s-%s' "${out##* }" "$parts"
}

# Whether file $1 matches ETag $2. The part size is not published, so try
# every whole MiB size that yields the ETag's part count (Cursor uses 8 MiB).
etag_matches() {
	local file=$1 etag=$2 size parts part_mib
	if [[ $etag =~ ^[0-9a-f]{32}$ ]]; then
		[[ "$(s3_etag "$file" 0 0)" == "$etag" ]]
		return
	fi
	parts="${etag##*-}"
	size="$(size_of "$file")"
	for ((part_mib = 5; part_mib <= 512; part_mib++)); do
		if (((size + part_mib * 1048576 - 1) / (part_mib * 1048576) == parts)) &&
			[[ "$(s3_etag "$file" "$parts" "$part_mib")" == "$etag" ]]; then
			return 0
		fi
	done
	return 1
}

# Resolve every platform first so the output directory can be named for the
# version before any large download starts.
VERSION="" COMMIT=""
plats=() urls=() sizes=() etags=() files=()

add_artifact() {
	local platform=$1 url=$2 ext=$3 headers size etag
	[[ $ext =~ ^\.[A-Za-z0-9]+(\.[A-Za-z0-9]+)*$ ]] || fail "unsafe filename extension for ${platform}: ${ext}."
	if [[ $url != https://* ]]; then
		fail "refusing non-HTTPS URL for ${platform}: ${url}"
	fi
	headers="$(curl -fsSI --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 30 --url "$url" 2>/dev/null | tr -d '\r')" ||
		fail "could not reach ${url}."
	size="$(awk 'tolower($1) == "content-length:" { n = $2 } END { print n }' <<<"$headers")"
	etag="$(awk 'tolower($1) == "etag:" { e = $2 } END { print e }' <<<"$headers" | tr -d '"')"
	if [[ ! $size =~ ^[0-9]+$ ]]; then
		fail "no size reported for ${url}."
	fi
	if [[ ! $etag =~ ^[0-9a-f]{32}(-[0-9]+)?$ ]]; then
		fail "unexpected ETag '${etag}' for ${url}."
	fi
	plats+=("$platform")
	urls+=("$url")
	sizes+=("$size")
	etags+=("$etag")
	files+=("cursor-ide-${VERSION}-${platform}${ext}")
}

extension_of() {
	case "$1" in
	*.tar.gz) printf '.tar.gz' ;;
	*) printf '.%s' "${1##*.}" ;;
	esac
}

echo "Querying ${API_URL} (${TRACK})..."
for platform in "${PLATFORMS[@]}"; do
	if ! response="$(metadata_curl "${API_URL}?platform=${platform}&releaseTrack=${TRACK}" \
		-sSL --connect-timeout 10 --max-time 30 --write-out $'\n%{http_code}')"; then
		fail "could not fetch download link for ${platform}."
	fi
	status="${response##*$'\n'}"
	if [[ $status == 400 || $status == 404 ]]; then
		echo "  [${platform}] no download link (HTTP ${status}), skipping"
		continue
	fi
	[[ $status == 200 ]] || fail "download link for ${platform} returned HTTP ${status}."
	info="${response%$'\n'*}"
	ver="$(jq -r '.version // empty' <<<"$info")"
	commit="$(jq -r '.commitSha // empty' <<<"$info")"
	if [[ ! $ver =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! $commit =~ ^[0-9a-f]{40}$ ]]; then
		fail "malformed release entry for ${platform} on the ${TRACK} track."
	fi
	if [[ -z $VERSION ]]; then
		VERSION="$ver" COMMIT="$commit"
	elif [[ $ver != "$VERSION" || $commit != "$COMMIT" ]]; then
		fail "${platform} release ${ver} (${commit:0:7}) differs from ${VERSION} (${COMMIT:0:7}); retry after the rollout."
	fi

	url="$(jq -r '.downloadUrl // empty' <<<"$info")"
	[[ -n $url ]] || fail "no download URL for ${platform}."
	add_artifact "$platform" "$url" "$(extension_of "$url")"
	# Linux also offers distribution packages beside the AppImage.
	for field in debUrl rpmUrl; do
		url="$(jq -r --arg f "$field" '.[$f] // empty' <<<"$info")"
		[[ -z $url ]] || add_artifact "$platform" "$url" "$(extension_of "$url")"
	done
done

[[ -n $VERSION ]] || fail "no usable releases found."

echo "Version ${VERSION}, commit ${COMMIT:0:7} (${#files[@]} installers)"

outdir="cursor-ide-${VERSION}"
mkdir -p "$outdir"
cd "$outdir"
stage_dir="$(mktemp -d .download.XXXXXXXX)"
trap 'cleanup_mirror_stage "$stage_dir"' EXIT
lock_mirror "$stage_dir"

sums_file="cursor-ide-${VERSION}-sha256sums.txt"
sums_path="$stage_dir/.sums"
: >"$sums_path"

check_mirror_names "$sums_file" "${files[@]}"
for i in "${!files[@]}"; do
	file="${files[i]}"
	size="${sizes[i]}"
	etag="${etags[i]}"
	echo "[${plats[i]}] ${file} ($((size / 1048576)) MiB)"

	# Skip only when the existing file already has the advertised size and ETag.
	if [[ -f $file && "$(size_of "$file")" == "$size" ]] && etag_matches "$file" "$etag"; then
		echo "  already complete, skipping"
		actual="$(sha256_of "$file")"
		printf '%s  %s\n' "$actual" "$file" >>"$sums_path"
		continue
	fi

	part="$stage_dir/$file"
	curl -fL --progress-bar -C - -R \
		--proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
		--retry 3 --retry-delay 2 --connect-timeout 15 \
		--url "${urls[i]}" -o "$part"
	# curl 8.14 exits 0 when --retry meets an HTTP error it does not retry,
	# leaving no file behind.
	[[ -f $part ]] || fail "download of ${file} failed."

	actual_size="$(size_of "$part")"
	if [[ $actual_size != "$size" ]]; then
		echo "Error: size mismatch for ${file}: expected ${size}, got ${actual_size}." >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	if ! etag_matches "$part" "$etag"; then
		echo "Error: ${file} does not match its ETag ${etag}." >&2
		echo "  re-run to download it fresh." >&2
		exit 1
	fi
	echo "  size and ETag matched; no upstream checksum to verify"
	actual="$(sha256_of "$part")"
	printf '%s  %s\n' "$actual" "$file" >>"$sums_path"
done

publish_mirror "$stage_dir" "$sums_path" "$sums_file"

echo
echo "SHA256 sums written to ${outdir}/${sums_file}"
cat "$sums_file"
